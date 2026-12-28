// SPDX-License-Identifier: MIT
#include "spirv-transpile-targets.h"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <map>
#include <set>
#include <sstream>

namespace tsfg::unified {

namespace {

enum class GpuTargetLang { Msl, Wgsl, Hlsl };

std::string formatFloatLit(const HirExpr &e) {
  uint32_t bits = parseFloat32Bits(e);
  float fv = 0.0f;
  std::memcpy(&fv, &bits, sizeof(fv));
  if (!std::isfinite(fv)) return "0.0";
  std::ostringstream os;
  os.precision(8);
  os << fv;
  std::string s = os.str();
  if (s.find('.') == std::string::npos && s.find('e') == std::string::npos &&
      s.find('E') == std::string::npos) {
    s += ".0";
  }
  return s;
}

std::string mapScalarType(llvm::StringRef ty, GpuTargetLang lang) {
  if (ty == "bool" || ty == "boolean") return "bool";
  if (ty == "f16") return (lang == GpuTargetLang::Msl) ? "half" : "f16";
  if (ty == "f32" || ty == "f64" || ty == "number") return (lang == GpuTargetLang::Wgsl) ? "f32" : "float";
  if (ty == "u32" || ty == "u16" || ty == "u8") return (lang == GpuTargetLang::Wgsl) ? "u32" : "uint";
  if (ty == "i32" || ty == "i16" || ty == "i8") return (lang == GpuTargetLang::Wgsl) ? "i32" : "int";
  if (ty == "Vec2f") {
    if (lang == GpuTargetLang::Wgsl) return "vec2<f32>";
    return "float2";
  }
  if (ty == "Vec3f") {
    if (lang == GpuTargetLang::Wgsl) return "vec3<f32>";
    return "float3";
  }
  if (ty == "Vec4f" || ty == "Quatf") {
    if (lang == GpuTargetLang::Wgsl) return "vec4<f32>";
    return "float4";
  }
  if (ty == "Mat4f") {
    if (lang == GpuTargetLang::Wgsl) return "mat4x4<f32>";
    return (lang == GpuTargetLang::Msl) ? "float4x4" : "float4x4";
  }
  if (ty == "IndirectDispatchArgs") return "IndirectDispatchArgs";
  return ty.str();
}

std::string mapHlslScalarType(llvm::StringRef ty) {
  if (ty == "f16") return "half";
  return mapScalarType(ty, GpuTargetLang::Hlsl);
}

std::string mapTypeForTarget(llvm::StringRef ty, GpuTargetLang lang) {
  return (lang == GpuTargetLang::Hlsl) ? mapHlslScalarType(ty) : mapScalarType(ty, lang);
}

struct TargetEmitter {
  const HirProgram &prog;
  const HirFunction &fn;
  const HirGpuKernel &gk;
  const GpuKernelV3Analysis &analysis;
  GpuTargetLang lang;
  std::ostringstream out;
  std::ostringstream stmtPrelude;
  int indent = 1;
  int tempCounter = 0;

  std::map<std::string, const GpuBindingLayoutV3 *> bindingsByName;
  struct BindlessAliasInfo {
    const GpuBindingLayoutV3 *binding = nullptr;
    std::string wgslPageVar;
    std::string hlslHandleVar;
    std::string mslPtrVar;
  };
  std::vector<std::map<std::string, BindlessAliasInfo>> aliasScopes{1};
  std::map<std::string, std::string> sharedLocalToName;
  std::map<std::string, std::string> sharedElemTypes;
  std::map<std::string, uint32_t> bindlessBaseIndex;
  std::map<std::string, uint32_t> megaBufBaseTypeOffset;
  std::map<std::string, std::string> megaBufVarByType;
  std::string error;

  const BindlessAliasInfo *lookupAlias(const std::string &nm) const {
    for (size_t i = aliasScopes.size(); i-- > 0;) {
      auto it = aliasScopes[i].find(nm);
      if (it != aliasScopes[i].end()) return it->second.binding ? &it->second : nullptr;
    }
    return nullptr;
  }

  BindlessAliasInfo *findAliasEntryMut(const std::string &nm) {
    for (size_t i = aliasScopes.size(); i-- > 0;) {
      auto it = aliasScopes[i].find(nm);
      if (it != aliasScopes[i].end()) return it->second.binding ? &it->second : nullptr;
    }
    return nullptr;
  }

  std::string emitBindlessAliasElemExpr(const BindlessAliasInfo &ai, const std::string &idx) const {
    if (lang == GpuTargetLang::Wgsl) {
      auto mit = megaBufVarByType.find(ai.binding->elementType);
      std::string megaVar = (mit != megaBufVarByType.end()) ? mit->second : "tsfg_mega";
      return megaVar + "[" + ai.wgslPageVar + " + (" + idx + ")]";
    }
    if (lang == GpuTargetLang::Hlsl) {
      return ai.hlslHandleVar + "[" + idx + "]";
    }
    return ai.mslPtrVar + "[" + idx + "]";
  }

  std::string emitBindlessHandleElemExpr(const HirExpr &handleExpr, const std::string &idx) {
    if (handleExpr.kind == "elem_get" && handleExpr.receiver && handleExpr.receiver->kind == "local") {
      auto bit = bindingsByName.find(handleExpr.receiver->name);
      if (bit != bindingsByName.end() && bit->second->kind == "bindless_buffer_array") {
        const auto &b = *bit->second;
        std::string slotIdx = emitExpr(!handleExpr.args.empty() ? handleExpr.args[0].get() : handleExpr.right.get());
        if (lang == GpuTargetLang::Msl) {
          return "tsfg_args." + b.name + "[" + slotIdx + "][" + idx + "]";
        }
        if (lang == GpuTargetLang::Wgsl) {
          std::string megaVar = megaBufVarByType[b.elementType];
          uint32_t tblOff = megaBufBaseTypeOffset[b.name];
          std::string pageIdx = (tblOff == 0) ? slotIdx : (std::to_string(tblOff) + "u + (" + slotIdx + ")");
          return megaVar + "[tsfg_page_table[" + pageIdx + "] + (" + idx + ")]";
        }
        std::string res = emitHlslBindlessResourceExpr(b, slotIdx, isBindlessAccessDivergent(&handleExpr));
        return res + "[" + idx + "]";
      }
    }
    return "";
  }

  void emitIndent() {
    for (int i = 0; i < indent; ++i) out << "  ";
  }

  void collectReferencedStructs(llvm::StringRef ty, std::vector<const HirTypeDecl *> &order,
                                std::set<std::string> &seen) {
    if (ty.empty() || ty == "IndirectDispatchArgs") return;
    if (isScalarType(ty) || isSimdMathValueType(ty)) return;
    const auto *td = prog.findType(ty);
    if (!td || seen.count(td->id)) return;
    seen.insert(td->id);
    for (const auto &f : td->fields) {
      collectReferencedStructs(f.type, order, seen);
    }
    order.push_back(td);
  }

  void collectSharedBindingStmt(const HirStmt &s) {
    if (s.kind == "var" && s.expr && s.expr->kind == "gpu_shared" && s.expr->op == "declare") {
      sharedLocalToName[s.name] = s.expr->name;
      sharedElemTypes[s.expr->name] = s.expr->ownerType;
    }
    if (s.init) collectSharedBindingStmt(*s.init);
    collectSharedBindings(s.thenStmts);
    collectSharedBindings(s.elseStmts);
    collectSharedBindings(s.body);
  }

  void collectSharedBindings(const std::vector<HirStmt> &stmts) {
    for (const auto &s : stmts) collectSharedBindingStmt(s);
  }

  bool isBindlessAccessDivergent(const HirExpr *e) const {
    auto it = analysis.exprIsDivergentBindless.find(e);
    return it != analysis.exprIsDivergentBindless.end() ? it->second : false;
  }

  std::string emitBuiltin(llvm::StringRef op) {
    if (lang == GpuTargetLang::Msl) {
      if (op == "gpuGlobalInvocationIdX") return "tsfg_gid.x";
      if (op == "gpuGlobalInvocationIdY") return "tsfg_gid.y";
      if (op == "gpuGlobalInvocationIdZ") return "tsfg_gid.z";
      if (op == "gpuLocalInvocationIdX") return "tsfg_lid.x";
      if (op == "gpuLocalInvocationIdY") return "tsfg_lid.y";
      if (op == "gpuLocalInvocationIdZ") return "tsfg_lid.z";
      if (op == "gpuWorkgroupIdX") return "tsfg_wid.x";
      if (op == "gpuWorkgroupIdY") return "tsfg_wid.y";
      if (op == "gpuWorkgroupIdZ") return "tsfg_wid.z";
      if (op == "gpuLocalInvocationIndex") return "tsfg_lidx";
      if (op == "gpuWorkgroupBarrier") return "threadgroup_barrier(mem_flags::mem_threadgroup)";
    } else if (lang == GpuTargetLang::Wgsl) {
      if (op == "gpuGlobalInvocationIdX") return "tsfg_gid.x";
      if (op == "gpuGlobalInvocationIdY") return "tsfg_gid.y";
      if (op == "gpuGlobalInvocationIdZ") return "tsfg_gid.z";
      if (op == "gpuLocalInvocationIdX") return "tsfg_lid.x";
      if (op == "gpuLocalInvocationIdY") return "tsfg_lid.y";
      if (op == "gpuLocalInvocationIdZ") return "tsfg_lid.z";
      if (op == "gpuWorkgroupIdX") return "tsfg_wid.x";
      if (op == "gpuWorkgroupIdY") return "tsfg_wid.y";
      if (op == "gpuWorkgroupIdZ") return "tsfg_wid.z";
      if (op == "gpuLocalInvocationIndex") return "tsfg_lidx";
      if (op == "gpuWorkgroupBarrier") return "workgroupBarrier()";
    } else {
      if (op == "gpuGlobalInvocationIdX") return "tsfg_gid.x";
      if (op == "gpuGlobalInvocationIdY") return "tsfg_gid.y";
      if (op == "gpuGlobalInvocationIdZ") return "tsfg_gid.z";
      if (op == "gpuLocalInvocationIdX") return "tsfg_lid.x";
      if (op == "gpuLocalInvocationIdY") return "tsfg_lid.y";
      if (op == "gpuLocalInvocationIdZ") return "tsfg_lid.z";
      if (op == "gpuWorkgroupIdX") return "tsfg_wid.x";
      if (op == "gpuWorkgroupIdY") return "tsfg_wid.y";
      if (op == "gpuWorkgroupIdZ") return "tsfg_wid.z";
      if (op == "gpuLocalInvocationIndex") return "tsfg_lidx";
      if (op == "gpuWorkgroupBarrier") return "GroupMemoryBarrierWithGroupSync()";
    }
    return "0u";
  }

  std::string emitBindingExpr(const GpuBindingLayoutV3 &b) const {
    if (lang == GpuTargetLang::Msl) {
      if (b.isPushConstant) return "tsfg_pc";
      return "tsfg_args." + b.name;
    }
    if (lang == GpuTargetLang::Wgsl) {
      if (b.isPushConstant) return "tsfg_pc";
      return b.name;
    }
    if (b.isPushConstant) return "tsfg_pc";
    return b.name;
  }

  std::string mapNamedStruct(llvm::StringRef ty) const {
    if (const auto *td = prog.findType(ty)) return td->name;
    size_t col = ty.rfind(':');
    if (col != llvm::StringRef::npos) return ty.drop_front(col + 1).str();
    return ty.str();
  }

  std::string mapTy(llvm::StringRef ty) const {
    if (ty == "bool" || ty == "boolean" || ty == "f16" || ty == "f32" || ty == "f64" ||
        ty == "number" || ty == "u32" || ty == "u16" || ty == "u8" ||
        ty == "i32" || ty == "i16" || ty == "i8" ||
        ty == "Vec2f" || ty == "Vec3f" || ty == "Vec4f" || ty == "Quatf" ||
        ty == "Mat4f" || ty == "IndirectDispatchArgs") {
      return mapTypeForTarget(ty, lang);
    }
    return mapNamedStruct(ty);
  }

  std::string emitHlslBindlessResourceExpr(const GpuBindingLayoutV3 &b,
                                            const std::string &idxStr,
                                            bool divergent) {
    uint32_t base = bindlessBaseIndex[b.name];
    std::string rawSlot = std::to_string(base) + "u + (" + idxStr + ")";
    std::string slotExpr = divergent ? ("NonUniformResourceIndex(" + rawSlot + ")") : rawSlot;
    std::string bufType = (b.access == "readonly")
                              ? ("StructuredBuffer<" + mapTy(b.elementType) + ">")
                              : ("RWStructuredBuffer<" + mapTy(b.elementType) + ">");
    std::string ty = (b.kind == "bindless_texture_2d_array")
                         ? "Texture2D<float4>"
                         : bufType;
    std::string tmp = "_tsfg_res_" + std::to_string(tempCounter++);
    for (int i = 0; i < indent; ++i) stmtPrelude << "  ";
    stmtPrelude << ty << " " << tmp << " = ResourceDescriptorHeap[" << slotExpr << "];\n";
    return tmp;
  }

  std::string emitAtomic(const HirExpr &e) {
    if (!e.receiver || e.args.size() < 2) return "0";
    std::string idx = emitExpr(e.args[0].get());
    std::string val = emitExpr(e.args[1].get());
    std::string desired = (e.args.size() >= 3) ? emitExpr(e.args[2].get()) : "";
    std::string elemRef;
    if (e.receiver->kind == "elem_get") {
      elemRef = emitBindlessHandleElemExpr(*e.receiver, idx);
    }
    if (elemRef.empty() && e.receiver->kind == "local") {
      std::string targetName = e.receiver->name;
      if (const BindlessAliasInfo *ai = lookupAlias(targetName)) {
        elemRef = emitBindlessAliasElemExpr(*ai, idx);
      } else {
        auto sit = sharedLocalToName.find(targetName);
        std::string arrRef = (sit != sharedLocalToName.end())
                                 ? ("tsfg_wg_" + sit->second)
                                 : (bindingsByName.count(targetName)
                                        ? emitBindingExpr(*bindingsByName[targetName])
                                        : targetName);
        elemRef = arrRef + "[" + idx + "]";
      }
    }
    if (elemRef.empty()) return "0";
    if (lang == GpuTargetLang::Wgsl) {
      if (e.op == "gpuAtomicAdd") return "atomicAdd(&" + elemRef + ", " + val + ")";
      if (e.op == "gpuAtomicSub") return "atomicSub(&" + elemRef + ", " + val + ")";
      if (e.op == "gpuAtomicMin") return "atomicMin(&" + elemRef + ", " + val + ")";
      if (e.op == "gpuAtomicMax") return "atomicMax(&" + elemRef + ", " + val + ")";
      if (e.op == "gpuAtomicAnd") return "atomicAnd(&" + elemRef + ", " + val + ")";
      if (e.op == "gpuAtomicOr") return "atomicOr(&" + elemRef + ", " + val + ")";
      if (e.op == "gpuAtomicXor") return "atomicXor(&" + elemRef + ", " + val + ")";
      if (e.op == "gpuAtomicExchange") return "atomicExchange(&" + elemRef + ", " + val + ")";
      return "atomicCompareExchangeWeak(&" + elemRef + ", " + val + ", " + desired + ").old_value";
    }
    if (lang == GpuTargetLang::Msl) {
      std::string fnName = "atomic_fetch_add_explicit";
      if (e.op == "gpuAtomicSub") fnName = "atomic_fetch_sub_explicit";
      else if (e.op == "gpuAtomicMin") fnName = "atomic_fetch_min_explicit";
      else if (e.op == "gpuAtomicMax") fnName = "atomic_fetch_max_explicit";
      else if (e.op == "gpuAtomicAnd") fnName = "atomic_fetch_and_explicit";
      else if (e.op == "gpuAtomicOr") fnName = "atomic_fetch_or_explicit";
      else if (e.op == "gpuAtomicXor") fnName = "atomic_fetch_xor_explicit";
      else if (e.op == "gpuAtomicExchange") fnName = "atomic_exchange_explicit";
      return fnName + "(&" + elemRef + ", " + val + ", memory_order_relaxed)";
    }
    // HLSL SM 6.6
    std::string tmp = "_tsfg_atom_" + std::to_string(tempCounter++);
    for (int i = 0; i < indent; ++i) stmtPrelude << "  ";
    stmtPrelude << mapTypeForTarget(e.type, lang) << " " << tmp << " = 0;\n";
    for (int i = 0; i < indent; ++i) stmtPrelude << "  ";
    if (e.op == "gpuAtomicAdd") stmtPrelude << "InterlockedAdd(" << elemRef << ", " << val << ", " << tmp << ");\n";
    else if (e.op == "gpuAtomicSub") stmtPrelude << "InterlockedAdd(" << elemRef << ", -(" << val << "), " << tmp << ");\n";
    else if (e.op == "gpuAtomicMin") stmtPrelude << "InterlockedMin(" << elemRef << ", " << val << ", " << tmp << ");\n";
    else if (e.op == "gpuAtomicMax") stmtPrelude << "InterlockedMax(" << elemRef << ", " << val << ", " << tmp << ");\n";
    else if (e.op == "gpuAtomicAnd") stmtPrelude << "InterlockedAnd(" << elemRef << ", " << val << ", " << tmp << ");\n";
    else if (e.op == "gpuAtomicOr") stmtPrelude << "InterlockedOr(" << elemRef << ", " << val << ", " << tmp << ");\n";
    else if (e.op == "gpuAtomicXor") stmtPrelude << "InterlockedXor(" << elemRef << ", " << val << ", " << tmp << ");\n";
    else if (e.op == "gpuAtomicExchange") stmtPrelude << "InterlockedExchange(" << elemRef << ", " << val << ", " << tmp << ");\n";
    else stmtPrelude << "InterlockedCompareExchange(" << elemRef << ", " << val << ", " << desired << ", " << tmp << ");\n";
    return tmp;
  }

  std::string emitNestedBindlessElemAccess(const HirExpr &outer, const HirExpr &inner,
                                            bool isStore, const std::string &rhsStr) {
    if (!inner.receiver || inner.receiver->kind != "local") return "0";
    auto bit = bindingsByName.find(inner.receiver->name);
    if (bit == bindingsByName.end()) return "0";
    const auto &b = *bit->second;
    std::string slotIdx = emitExpr(!inner.args.empty() ? inner.args[0].get() : inner.right.get());
    std::string elemIdx = emitExpr(!outer.args.empty() ? outer.args[0].get() : outer.right.get());
    bool divergent = isBindlessAccessDivergent(&inner);

    if (lang == GpuTargetLang::Msl) {
      std::string ref = "tsfg_args." + b.name + "[" + slotIdx + "][" + elemIdx + "]";
      if (!isStore) return ref;
      return ref + " " + (outer.op.empty() ? "=" : outer.op) + " " + rhsStr;
    }
    if (lang == GpuTargetLang::Wgsl) {
      std::string megaVar = megaBufVarByType[b.elementType];
      uint32_t tblOff = megaBufBaseTypeOffset[b.name];
      std::string pageIdx = (tblOff == 0) ? slotIdx : (std::to_string(tblOff) + "u + (" + slotIdx + ")");
      std::string ref = megaVar + "[tsfg_page_table[" + pageIdx + "] + (" + elemIdx + ")]";
      if (!isStore) return ref;
      return ref + " " + (outer.op.empty() ? "=" : outer.op) + " " + rhsStr;
    }
      // HLSL SM 6.6 ResourceDescriptorHeap[NonUniformResourceIndex(...)]
      // Store handle in a typed local statement before indexing (valid DXC SM 6.6 syntax).
      std::string res = emitHlslBindlessResourceExpr(b, slotIdx, divergent);
      std::string ref = res + "[" + elemIdx + "]";
      if (!isStore) return ref;
      return ref + " " + (outer.op.empty() ? "=" : outer.op) + " " + rhsStr;
  }

  std::string emitExpr(const HirExpr *e) {
    if (!e) return "0";
    if (e->kind == "int_lit") {
      if (e->type == "f32" || e->type == "f64" || e->type == "number") return formatFloatLit(*e);
      if (e->type == "u32") return e->intVal + "u";
      return e->intVal;
    }
    if (e->kind == "float_lit") {
      std::string s = formatFloatLit(*e);
      if (e->type == "f16") {
        if (lang == GpuTargetLang::Wgsl) return "f16(" + s + ")";
        return "((" + mapTypeForTarget("f16", lang) + ")(" + s + "))";
      }
      return s;
    }
    if (e->kind == "bool_lit") return e->boolVal ? "true" : "false";
    if (e->kind == "gpu_builtin") return emitBuiltin(e->op);
    if (e->kind == "gpu_shared") return "0";
    if (e->kind == "gpu_atomic") return emitAtomic(*e);
    if (e->kind == "gpu_indirect_args" && e->args.size() == 3) {
      std::string x = emitExpr(e->args[0].get());
      std::string y = emitExpr(e->args[1].get());
      std::string z = emitExpr(e->args[2].get());
      if (lang == GpuTargetLang::Hlsl) {
        return "IndirectDispatchArgs_make(" + x + ", " + y + ", " + z + ")";
      }
      return "IndirectDispatchArgs(" + x + ", " + y + ", " + z + ")";
    }
    if (e->kind == "gpu_subgroup") {
      if (e->op == "gpuSubgroupAdd" && e->args.size() == 1) {
        std::string v = emitExpr(e->args[0].get());
        if (lang == GpuTargetLang::Msl) return "simd_sum(" + v + ")";
        if (lang == GpuTargetLang::Wgsl) return "subgroupAdd(" + v + ")";
        return "WaveActiveSum(" + v + ")";
      }
      if (e->op == "gpuSubgroupBroadcast" && e->args.size() == 2) {
        std::string v = emitExpr(e->args[0].get());
        std::string lane = emitExpr(e->args[1].get());
        if (lang == GpuTargetLang::Msl) return "simd_broadcast(" + v + ", " + lane + ")";
        if (lang == GpuTargetLang::Wgsl) return "subgroupBroadcast(" + v + ", " + lane + ")";
        return "WaveReadLaneAt(" + v + ", " + lane + ")";
      }
    }
    if (e->kind == "gpu_packed") {
      if (e->op == "unpackHalf2x16" && e->args.size() == 1) {
        std::string a = emitExpr(e->args[0].get());
        if (lang == GpuTargetLang::Msl) return "float2(unpack_half2x16_to_float(" + a + "))";
        if (lang == GpuTargetLang::Wgsl) return "unpack2x16float(" + a + ")";
        return "float2(f16tof32(" + a + " & 0xFFFFu), f16tof32((" + a + ") >> 16u))";
      }
      if (e->op == "packHalf2x16" && e->args.size() == 1) {
        std::string a = emitExpr(e->args[0].get());
        if (lang == GpuTargetLang::Msl) return "pack_float_to_half2x16(" + a + ")";
        if (lang == GpuTargetLang::Wgsl) return "pack2x16float(" + a + ")";
        return "(f32tof16((" + a + ").x) | (f32tof16((" + a + ").y) << 16u))";
      }
    }
    if (e->kind == "gpu_tex" && e->receiver && e->receiver->kind == "elem_get" &&
        e->receiver->receiver && e->args.size() == 2) {
      auto bit = bindingsByName.find(e->receiver->receiver->name);
      if (bit != bindingsByName.end()) {
        const auto &b = *bit->second;
        std::string slotIdx = emitExpr(!e->receiver->args.empty() ? e->receiver->args[0].get()
                                                                  : e->receiver->right.get());
        std::string c0 = emitExpr(e->args[0].get());
        std::string c1 = emitExpr(e->args[1].get());
        bool divergent = isBindlessAccessDivergent(e->receiver.get());
        if (lang == GpuTargetLang::Msl) {
          std::string tex = "tsfg_args." + b.name + "[" + slotIdx + "]";
          if (e->op == "gpuTextureLoad2D") {
            return tex + ".read(uint2(" + c0 + ", " + c1 + "))";
          }
          return tex + ".sample(tsfg_linear_sampler, float2(" + c0 + ", " + c1 + "), level(0.0))";
        }
        if (lang == GpuTargetLang::Hlsl) {
          std::string tex = emitHlslBindlessResourceExpr(b, slotIdx, divergent);
          if (e->op == "gpuTextureLoad2D") {
            return tex + ".Load(int3(int(" + c0 + "), int(" + c1 + "), 0))";
          }
          return tex + ".SampleLevel(tsfg_linear_sampler, float2(" + c0 + ", " + c1 + "), 0.0)";
        }
      }
    }
    if (e->kind == "local") {
      auto bit = bindingsByName.find(e->name);
      if (bit != bindingsByName.end()) return emitBindingExpr(*bit->second);
      return e->name;
    }
    if (e->kind == "prop_get") {
      if (e->receiver && e->receiver->kind == "local") {
        auto bit = bindingsByName.find(e->receiver->name);
        if (bit != bindingsByName.end() && e->name == "value") {
          return emitBindingExpr(*bit->second);
        }
      }
      return "(" + emitExpr(e->receiver.get()) + ")." + e->name;
    }
    if (e->kind == "elem_get") {
      if (e->receiver && e->receiver->kind == "elem_get") {
        return emitNestedBindlessElemAccess(*e, *e->receiver, false, "");
      }
      if (e->receiver && e->receiver->kind == "local") {
        std::string idx = emitExpr(!e->args.empty() ? e->args[0].get() : e->right.get());
        auto sit = sharedLocalToName.find(e->receiver->name);
        if (sit != sharedLocalToName.end()) return "tsfg_wg_" + sit->second + "[" + idx + "]";
        if (const BindlessAliasInfo *ai = lookupAlias(e->receiver->name)) {
          return emitBindlessAliasElemExpr(*ai, idx);
        }
        auto bit = bindingsByName.find(e->receiver->name);
        if (bit != bindingsByName.end()) {
          if (bit->second->isBindless) {
            if (lang == GpuTargetLang::Hlsl) {
              return emitHlslBindlessResourceExpr(*bit->second, idx, isBindlessAccessDivergent(e));
            }
            if (lang == GpuTargetLang::Wgsl && bit->second->kind == "bindless_buffer_array") {
              uint32_t tblOff = megaBufBaseTypeOffset[bit->second->name];
              std::string pageIdx = (tblOff == 0) ? idx : (std::to_string(tblOff) + "u + (" + idx + ")");
              return "tsfg_page_table[" + pageIdx + "]";
            }
            return emitBindingExpr(*bit->second) + "[" + idx + "]";
          }
          return emitBindingExpr(*bit->second) + "[" + idx + "]";
        }
      }
      return emitExpr(e->receiver.get()) + "[" +
             emitExpr(!e->args.empty() ? e->args[0].get() : e->right.get()) + "]";
    }
    if (e->kind == "elem_set") {
      const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
      std::string rhs = emitExpr(rhsNode);
      if (e->receiver && e->receiver->kind == "elem_get") {
        return emitNestedBindlessElemAccess(*e, *e->receiver, true, rhs);
      }
      if (e->receiver && e->receiver->kind == "local") {
        std::string idx = emitExpr(!e->args.empty() ? e->args[0].get() : e->left.get());
        std::string op = e->op.empty() ? "=" : e->op;
        auto sit = sharedLocalToName.find(e->receiver->name);
        if (sit != sharedLocalToName.end()) return "tsfg_wg_" + sit->second + "[" + idx + "] " + op + " " + rhs;
        if (const BindlessAliasInfo *ai = lookupAlias(e->receiver->name)) {
          return emitBindlessAliasElemExpr(*ai, idx) + " " + op + " " + rhs;
        }
        auto bit = bindingsByName.find(e->receiver->name);
        if (bit != bindingsByName.end()) return emitBindingExpr(*bit->second) + "[" + idx + "] " + op + " " + rhs;
      }
      return "0";
    }
    if (e->kind == "vec_op") {
      std::string ty = mapTypeForTarget(
          e->op == "vec2f" ? "Vec2f" : (e->op == "vec3f" ? "Vec3f" : "Vec4f"), lang);
      std::string s = ty + "(";
      for (size_t i = 0; i < e->args.size(); ++i) {
        if (i) s += ", ";
        s += emitExpr(e->args[i].get());
      }
      return s + ")";
    }
    if (e->kind == "convert" || e->kind == "cast") {
      std::string src = emitExpr(e->left.get());
      std::string dstTy = mapTypeForTarget(e->type, lang);
      if (lang == GpuTargetLang::Wgsl) return dstTy + "(" + src + ")";
      return "(" + dstTy + ")(" + src + ")";
    }
    if (e->kind == "unary") {
      std::string inner = emitExpr(e->left.get());
      if (e->op == "++" || e->op == "--") {
        return e->prefix ? (e->op + inner) : (inner + e->op);
      }
      return "(" + e->op + inner + ")";
    }
    if (e->kind == "binary") {
      std::string op = e->op;
      if (op == "===") op = "==";
      else if (op == "!==") op = "!=";
      else if (op == ">>>") op = ">>";
      return "(" + emitExpr(e->left.get()) + " " + op + " " + emitExpr(e->right.get()) + ")";
    }
    if (e->kind == "ternary") {
      std::string c = emitExpr(e->cond.get());
      std::string tv = emitExpr(e->thenExpr.get());
      std::string ev = emitExpr(e->elseExpr.get());
      if (lang == GpuTargetLang::Wgsl) return "select(" + ev + ", " + tv + ", " + c + ")";
      return "(" + c + " ? " + tv + " : " + ev + ")";
    }
    if (e->kind == "assign") {
      std::string op = e->op.empty() ? "=" : e->op;
      return emitExpr(e->left.get()) + " " + op + " " + emitExpr(e->right.get());
    }
    if (e->kind == "math_op" && !e->args.empty()) {
      std::string a0 = emitExpr(e->args[0].get());
      if (e->args.size() >= 2) {
        return e->op + "(" + a0 + ", " + emitExpr(e->args[1].get()) + ")";
      }
      return e->op + "(" + a0 + ")";
    }
    return "0";
  }

  void emitPreLines(const std::string &pre, int extraIndent) {
    if (pre.empty()) return;
    if (extraIndent <= 0) {
      out << pre;
      return;
    }
    std::string pad(static_cast<size_t>(extraIndent) * 2u, ' ');
    size_t pos = 0;
    while (pos < pre.size()) {
      size_t nl = pre.find('\n', pos);
      if (nl == std::string::npos) {
        out << pad << pre.substr(pos);
        break;
      }
      out << pad << pre.substr(pos, nl - pos + 1);
      pos = nl + 1;
    }
  }

  std::string drainStmtPrelude() {
    std::string pre = stmtPrelude.str();
    if (!pre.empty()) {
      stmtPrelude.str("");
      stmtPrelude.clear();
    }
    return pre;
  }

  void flushStmtPrelude() {
    std::string pre = drainStmtPrelude();
    if (!pre.empty()) out << pre;
  }

  bool tryEmitBindlessAliasAssign(const HirExpr &assignExpr) {
    if (assignExpr.kind != "assign" || !assignExpr.left || assignExpr.left->kind != "local" || !assignExpr.right) {
      return false;
    }
    BindlessAliasInfo *dst = findAliasEntryMut(assignExpr.left->name);
    if (!dst) return false;
    if (assignExpr.right->kind == "local") {
      const BindlessAliasInfo *src = lookupAlias(assignExpr.right->name);
      if (!src) return false;
      emitIndent();
      if (lang == GpuTargetLang::Wgsl) out << dst->wgslPageVar << " = " << src->wgslPageVar << ";\n";
      else if (lang == GpuTargetLang::Hlsl) out << dst->hlslHandleVar << " = " << src->hlslHandleVar << ";\n";
      else out << dst->mslPtrVar << " = " << src->mslPtrVar << ";\n";
      dst->binding = src->binding;
      return true;
    }
    if (assignExpr.right->kind == "elem_get" && assignExpr.right->receiver &&
        assignExpr.right->receiver->kind == "local") {
      auto bit = bindingsByName.find(assignExpr.right->receiver->name);
      if (bit == bindingsByName.end() || bit->second->kind != "bindless_buffer_array") return false;
      const auto &b = *bit->second;
      std::string slotIdx = emitExpr(!assignExpr.right->args.empty() ? assignExpr.right->args[0].get()
                                                                     : assignExpr.right->right.get());
      flushStmtPrelude();
      if (lang == GpuTargetLang::Wgsl) {
        uint32_t tblOff = megaBufBaseTypeOffset[b.name];
        std::string pageIdx = (tblOff == 0) ? slotIdx : (std::to_string(tblOff) + "u + (" + slotIdx + ")");
        emitIndent();
        out << dst->wgslPageVar << " = tsfg_page_table[" << pageIdx << "];\n";
      } else if (lang == GpuTargetLang::Hlsl) {
        std::string resVar = emitHlslBindlessResourceExpr(b, slotIdx, isBindlessAccessDivergent(assignExpr.right.get()));
        flushStmtPrelude();
        emitIndent();
        out << dst->hlslHandleVar << " = " << resVar << ";\n";
      } else {
        emitIndent();
        out << dst->mslPtrVar << " = tsfg_args." << b.name << "[" << slotIdx << "];\n";
      }
      dst->binding = &b;
      return true;
    }
    return false;
  }

  void emitStmt(const HirStmt &s) {
    if (s.kind == "var") {
      if (s.expr && s.expr->kind == "gpu_shared") return;
      if (s.expr && s.expr->kind == "local") {
        if (const BindlessAliasInfo *src = lookupAlias(s.expr->name)) {
          if (lang == GpuTargetLang::Wgsl) {
            std::string pageVar = "_tsfg_page_" + std::to_string(tempCounter++);
            emitIndent();
            out << (s.mutableVar ? "var " : "let ") << pageVar << ": u32 = " << src->wgslPageVar << ";\n";
            aliasScopes.back()[s.name] = {src->binding, pageVar, "", ""};
          } else if (lang == GpuTargetLang::Hlsl) {
            std::string resVar = "_tsfg_res_" + std::to_string(tempCounter++);
            std::string bufType = (src->binding->access == "readonly")
                                      ? ("StructuredBuffer<" + mapTy(src->binding->elementType) + ">")
                                      : ("RWStructuredBuffer<" + mapTy(src->binding->elementType) + ">");
            emitIndent();
            out << bufType << " " << resVar << " = " << src->hlslHandleVar << ";\n";
            aliasScopes.back()[s.name] = {src->binding, "", resVar, ""};
          } else {
            std::string ptrVar = "_tsfg_buf_" + std::to_string(tempCounter++);
            emitIndent();
            out << "device " << (src->binding->access == "readonly" ? "const " : "")
                << mapTy(src->binding->elementType) << "* " << ptrVar << " = " << src->mslPtrVar << ";\n";
            aliasScopes.back()[s.name] = {src->binding, "", "", ptrVar};
          }
          return;
        }
      }
      if (s.expr && s.expr->kind == "elem_get" && s.expr->receiver && s.expr->receiver->kind == "local") {
        auto bit = bindingsByName.find(s.expr->receiver->name);
        if (bit != bindingsByName.end() && bit->second->kind == "bindless_buffer_array") {
          const auto &b = *bit->second;
          std::string slotIdx = emitExpr(!s.expr->args.empty() ? s.expr->args[0].get() : s.expr->right.get());
          if (lang == GpuTargetLang::Wgsl) {
            uint32_t tblOff = megaBufBaseTypeOffset[b.name];
            std::string pageIdx = (tblOff == 0) ? slotIdx : (std::to_string(tblOff) + "u + (" + slotIdx + ")");
            std::string pageVar = "_tsfg_page_" + std::to_string(tempCounter++);
            flushStmtPrelude();
            emitIndent();
            out << (s.mutableVar ? "var " : "let ") << pageVar << ": u32 = tsfg_page_table[" << pageIdx << "];\n";
            aliasScopes.back()[s.name] = {&b, pageVar, "", ""};
            return;
          }
          if (lang == GpuTargetLang::Hlsl) {
            std::string resVar = emitHlslBindlessResourceExpr(b, slotIdx, isBindlessAccessDivergent(s.expr.get()));
            flushStmtPrelude();
            aliasScopes.back()[s.name] = {&b, "", resVar, ""};
            return;
          }
          std::string ptrVar = "_tsfg_buf_" + std::to_string(tempCounter++);
          flushStmtPrelude();
          emitIndent();
          out << "device " << (b.access == "readonly" ? "const " : "")
              << mapTy(b.elementType) << "* " << ptrVar << " = tsfg_args."
              << b.name << "[" << slotIdx << "];\n";
          aliasScopes.back()[s.name] = {&b, "", "", ptrVar};
          return;
        }
      }
      aliasScopes.back()[s.name] = {}; // shadow any outer bindless alias
      std::string init = s.expr ? emitExpr(s.expr.get()) : "0";
      flushStmtPrelude();
      emitIndent();
      if (lang == GpuTargetLang::Wgsl) {
        out << (s.mutableVar ? "var " : "let ") << s.name << ": "
            << mapTy(s.type) << " = " << init << ";\n";
      } else {
        out << mapTy(s.type) << " " << s.name << " = " << init << ";\n";
      }
      return;
    }
    if (s.kind == "expr") {
      if (!s.expr) return;
      if (tryEmitBindlessAliasAssign(*s.expr)) return;
      std::string ex = emitExpr(s.expr.get());
      flushStmtPrelude();
      if (s.expr->kind == "gpu_atomic" && lang == GpuTargetLang::Hlsl) return;
      emitIndent();
      out << ex << ";\n";
      return;
    }
    if (s.kind == "return") {
      emitIndent();
      out << "return;\n";
      return;
    }
    if (s.kind == "break" || s.kind == "continue") {
      emitIndent();
      out << s.kind << ";\n";
      return;
    }
    if (s.kind == "block" || s.kind == "labeled") {
      aliasScopes.emplace_back();
      for (const auto &st : s.body) emitStmt(st);
      aliasScopes.pop_back();
      return;
    }
    if (s.kind == "if") {
      std::string condStr = emitExpr(s.cond.get());
      flushStmtPrelude();
      emitIndent();
      out << "if (" << condStr << ") {\n";
      indent++;
      aliasScopes.emplace_back();
      for (const auto &st : s.thenStmts) emitStmt(st);
      aliasScopes.pop_back();
      indent--;
      if (!s.elseStmts.empty()) {
        emitIndent();
        out << "} else {\n";
        indent++;
        aliasScopes.emplace_back();
        for (const auto &st : s.elseStmts) emitStmt(st);
        aliasScopes.pop_back();
        indent--;
      }
      emitIndent();
      out << "}\n";
      return;
    }
    if (s.kind == "while") {
      aliasScopes.emplace_back();
      indent++;
      std::string condStr = emitExpr(s.cond.get());
      std::string condPre = drainStmtPrelude();
      indent--;
      if (condPre.empty()) {
        emitIndent();
        out << "while (" << condStr << ") {\n";
        indent++;
        for (const auto &st : s.body) emitStmt(st);
        indent--;
        emitIndent();
        out << "}\n";
      } else {
        emitIndent();
        out << "while (true) {\n";
        indent++;
        out << condPre;
        emitIndent();
        out << "if (!(" << condStr << ")) break;\n";
        for (const auto &st : s.body) emitStmt(st);
        indent--;
        emitIndent();
        out << "}\n";
      }
      aliasScopes.pop_back();
      return;
    }
    if (s.kind == "for") {
      aliasScopes.emplace_back();
      std::string initStr;
      std::string initPre;
      if (s.init && s.init->kind == "var") {
        std::string rhs = s.init->expr ? emitExpr(s.init->expr.get()) : "0";
        initPre = drainStmtPrelude();
        if (lang == GpuTargetLang::Wgsl) {
          initStr = "var " + s.init->name + ": " + mapTypeForTarget(s.init->type, lang) + " = " + rhs;
        } else {
          initStr = mapTypeForTarget(s.init->type, lang) + " " + s.init->name + " = " + rhs;
        }
      } else if (s.init && s.init->kind == "expr" && s.init->expr) {
        initStr = emitExpr(s.init->expr.get());
        initPre = drainStmtPrelude();
      }
      std::string condStr = s.cond ? emitExpr(s.cond.get()) : "true";
      std::string condPre = drainStmtPrelude();
      std::string updStr = s.update ? emitExpr(s.update.get()) : "";
      std::string updPre = drainStmtPrelude();
      if (initPre.empty() && condPre.empty() && updPre.empty()) {
        emitIndent();
        out << "for (" << initStr << "; " << condStr << "; " << updStr << ") {\n";
        indent++;
        for (const auto &st : s.body) emitStmt(st);
        indent--;
        emitIndent();
        out << "}\n";
      } else {
        emitIndent();
        out << "{\n";
        indent++;
        emitPreLines(initPre, 1);
        if (!initStr.empty()) {
          emitIndent();
          out << initStr << ";\n";
        }
        if (condPre.empty() && updPre.empty()) {
          emitIndent();
          out << "for (; " << condStr << "; " << updStr << ") {\n";
          indent++;
          for (const auto &st : s.body) emitStmt(st);
          indent--;
          emitIndent();
          out << "}\n";
        } else {
          std::string firstVar = "_tsfg_first_" + std::to_string(tempCounter++);
          emitIndent();
          if (lang == GpuTargetLang::Wgsl) out << "var " << firstVar << ": bool = true;\n";
          else out << "bool " << firstVar << " = true;\n";
          emitIndent();
          out << "while (true) {\n";
          indent++;
          if (!updStr.empty() || !updPre.empty()) {
            emitIndent();
            out << "if (!" << firstVar << ") {\n";
            indent++;
            emitPreLines(updPre, 3);
            if (!updStr.empty()) {
              emitIndent();
              out << updStr << ";\n";
            }
            indent--;
            emitIndent();
            out << "}\n";
          }
          emitIndent();
          out << firstVar << " = false;\n";
          emitPreLines(condPre, 2);
          emitIndent();
          out << "if (!(" << condStr << ")) break;\n";
          for (const auto &st : s.body) emitStmt(st);
          indent--;
          emitIndent();
          out << "}\n";
        }
        indent--;
        emitIndent();
        out << "}\n";
      }
      aliasScopes.pop_back();
    }
  }

  void setup() {
    for (const auto &b : analysis.allBindings) bindingsByName[b.name] = &b;
    collectSharedBindings(fn.body);

    uint32_t nextHlslIdx = 0;
    uint32_t nextPageBase = 0;
    for (const auto &b : analysis.descriptorBindings) {
      if (b.isBindless) {
        bindlessBaseIndex[b.name] = nextHlslIdx;
        nextHlslIdx += 1024u;
        if (b.kind == "bindless_buffer_array") {
          if (!megaBufVarByType.count(b.elementType)) {
            std::string safeName = "tsfg_mega_" + b.elementType;
            std::replace(safeName.begin(), safeName.end(), ':', '_');
            std::replace(safeName.begin(), safeName.end(), '/', '_');
            megaBufVarByType[b.elementType] = safeName;
          }
          megaBufBaseTypeOffset[b.name] = nextPageBase;
          nextPageBase += 256u;
        }
      }
    }
  }
};

} // namespace

bool parseGpuTargetsCsv(llvm::StringRef csv, GpuTargetSelection &out, std::string &errorOut) {
  out = GpuTargetSelection{false, false, false, false};
  if (csv.trim().empty()) {
    out.spirv = true;
    return true;
  }
  llvm::StringRef rem = csv;
  while (!rem.empty()) {
    auto [head, tail] = rem.split(',');
    std::string tok = head.trim().lower();
    rem = tail;
    if (tok.empty()) continue;
    if (tok == "spirv" || tok == "spv") out.spirv = true;
    else if (tok == "msl" || tok == "metal") out.msl = true;
    else if (tok == "wgsl" || tok == "webgpu") out.wgsl = true;
    else if (tok == "hlsl" || tok == "dxil" || tok == "d3d12") out.hlsl = true;
    else if (tok == "all") out = {true, true, true, true};
    else {
      errorOut = "[unified-gpu-targets] unsupported GPU target '" + tok +
                 "' (expected spirv,msl,wgsl,hlsl|all)";
      return false;
    }
  }
  if (!out.spirv && !out.msl && !out.wgsl && !out.hlsl) out.spirv = true;
  return true;
}

bool emitMslV3(const HirProgram &prog, const HirFunction &fn, const HirGpuKernel &gk,
               const GpuKernelV3Analysis &analysis, std::string &outSource,
               std::string &errorOut) {
  (void)errorOut;
  TargetEmitter em{prog, fn, gk, analysis, GpuTargetLang::Msl};
  em.setup();
  const int32_t wgX = gk.workgroupDims[0] > 0 ? gk.workgroupDims[0] : gk.workgroupSize;
  const int32_t wgY = gk.workgroupDims[1] > 0 ? gk.workgroupDims[1] : 1;
  const int32_t wgZ = gk.workgroupDims[2] > 0 ? gk.workgroupDims[2] : 1;

  std::vector<const HirTypeDecl *> structs;
  std::set<std::string> seen;
  for (const auto &b : analysis.allBindings) em.collectReferencedStructs(b.elementType, structs, seen);
  for (const auto &gs : gk.sharedBuffers) em.collectReferencedStructs(gs.elementType, structs, seen);

  em.out << "// Generated by tsfg Core IR GPU Compute v3 (MSL 3.0 Argument Buffers Tier 2)\n";
  em.out << "// Workgroup: [" << wgX << ", " << wgY << ", " << wgZ << "]\n";
  em.out << "#include <metal_stdlib>\nusing namespace metal;\n\n";
  em.out << "struct IndirectDispatchArgs { uint groupCountX; uint groupCountY; uint groupCountZ; };\n";
  for (const auto *td : structs) {
    em.out << "struct " << td->name << " {\n";
    for (const auto &f : td->fields) {
      em.out << "  " << mapTypeForTarget(f.type, GpuTargetLang::Msl) << " " << f.name << ";\n";
    }
    em.out << "};\n";
  }
  em.out << "\nconstexpr sampler tsfg_linear_sampler(coord::normalized, filter::linear, address::clamp_to_edge);\n";
  em.out << "struct TsfgArgBuffer0 {\n";
  for (const auto &b : analysis.descriptorBindings) {
    if (b.kind == "bindless_buffer_array") {
      em.out << "  array<device " << mapTypeForTarget(b.elementType, GpuTargetLang::Msl)
             << "*, 4096> " << b.name << " [[id(" << b.binding << ")]];\n";
    } else if (b.kind == "bindless_texture_2d_array") {
      em.out << "  array<texture2d<float>, 4096> " << b.name
             << " [[id(" << b.binding << ")]];\n";
    } else if (b.kind == "storage_buffer") {
      em.out << "  device " << (b.access == "readonly" ? "const " : "")
             << mapTypeForTarget(b.elementType, GpuTargetLang::Msl)
             << "* " << b.name << " [[id(" << b.binding << ")]];\n";
    } else {
      em.out << "  constant " << mapTypeForTarget(b.elementType, GpuTargetLang::Msl)
             << "& " << b.name << " [[id(" << b.binding << ")]];\n";
    }
  }
  em.out << "};\n\n";
  em.out << "kernel void " << gk.name << "(\n";
  em.out << "    constant TsfgArgBuffer0& tsfg_args [[buffer(0)]],\n";
  if (analysis.usesPushConstants) {
    em.out << "    constant " << em.mapTy(analysis.pushConstantElementType)
           << "& tsfg_pc [[buffer(1)]],\n";
  }
  em.out << "    uint3 tsfg_gid [[thread_position_in_grid]],\n";
  em.out << "    uint3 tsfg_lid [[thread_position_in_threadgroup]],\n";
  em.out << "    uint3 tsfg_wid [[threadgroup_position_in_grid]],\n";
  em.out << "    uint tsfg_lidx [[thread_index_in_threadgroup]]) {\n";
  for (const auto &gs : gk.sharedBuffers) {
    em.out << "  threadgroup " << mapTypeForTarget(gs.elementType, GpuTargetLang::Msl)
           << " tsfg_wg_" << gs.name << "[" << gs.count << "];\n";
  }
  for (const auto &st : fn.body) em.emitStmt(st);
  em.out << "}\n";
  outSource = em.out.str();
  return true;
}

bool emitWgslV3(const HirProgram &prog, const HirFunction &fn, const HirGpuKernel &gk,
                const GpuKernelV3Analysis &analysis, std::string &outSource,
                std::string &errorOut) {
  if (analysis.usesBindlessTextures) {
    errorOut = "[r11-gpu-webgpu-no-bindless-textures] WGSL 1.0 rejects BindlessTextures2D in @gpu_kernel '" +
               gk.name + "'";
    return false;
  }
  TargetEmitter em{prog, fn, gk, analysis, GpuTargetLang::Wgsl};
  em.setup();
  const int32_t wgX = gk.workgroupDims[0] > 0 ? gk.workgroupDims[0] : gk.workgroupSize;
  const int32_t wgY = gk.workgroupDims[1] > 0 ? gk.workgroupDims[1] : 1;
  const int32_t wgZ = gk.workgroupDims[2] > 0 ? gk.workgroupDims[2] : 1;

  std::vector<const HirTypeDecl *> structs;
  std::set<std::string> seen;
  for (const auto &b : analysis.allBindings) em.collectReferencedStructs(b.elementType, structs, seen);
  for (const auto &gs : gk.sharedBuffers) em.collectReferencedStructs(gs.elementType, structs, seen);

  em.out << "// Generated by tsfg Core IR GPU Compute v3 (WGSL 1.0 Mega-Buffer Virtual Page-Table)\n";
  if (analysis.usesFloat16) em.out << "enable f16;\n";
  if (analysis.usesSubgroups) em.out << "enable subgroups;\n";
  em.out << "\nstruct IndirectDispatchArgs { groupCountX: u32, groupCountY: u32, groupCountZ: u32 };\n";
  for (const auto *td : structs) {
    em.out << "struct " << td->name << " {\n";
    for (const auto &f : td->fields) {
      em.out << "  " << f.name << ": " << mapTypeForTarget(f.type, GpuTargetLang::Wgsl) << ",\n";
    }
    em.out << "};\n";
  }
  em.out << "\n";

  uint32_t nextWgslBinding = 0;
  if (analysis.usesBindlessBuffers) {
    em.out << "@group(0) @binding(" << nextWgslBinding++
           << ") var<storage, read> tsfg_page_table: array<u32>;\n";
    for (const auto &[elemTy, megaName] : em.megaBufVarByType) {
      em.out << "@group(0) @binding(" << nextWgslBinding++
             << ") var<storage, read_write> " << megaName << ": array<"
             << mapTypeForTarget(elemTy, GpuTargetLang::Wgsl) << ">;\n";
    }
  }
  for (const auto &b : analysis.descriptorBindings) {
    if (b.isBindless) continue;
    if (b.kind == "storage_buffer") {
      em.out << "@group(0) @binding(" << nextWgslBinding++ << ") var<storage, "
             << (b.access == "readonly" ? "read" : "read_write") << "> " << b.name
             << ": array<" << mapTypeForTarget(b.elementType, GpuTargetLang::Wgsl) << ">;\n";
    } else {
      em.out << "@group(0) @binding(" << nextWgslBinding++ << ") var<uniform> "
             << b.name << ": " << mapTypeForTarget(b.elementType, GpuTargetLang::Wgsl) << ";\n";
    }
  }
  if (analysis.usesPushConstants) {
    em.out << "@group(0) @binding(" << nextWgslBinding++ << ") var<uniform> tsfg_pc: "
           << em.mapTy(analysis.pushConstantElementType) << ";\n";
  }
  for (const auto &gs : gk.sharedBuffers) {
    em.out << "var<workgroup> tsfg_wg_" << gs.name << ": array<"
           << mapTypeForTarget(gs.elementType, GpuTargetLang::Wgsl) << ", " << gs.count << ">;\n";
  }

  em.out << "\n@compute @workgroup_size(" << wgX << ", " << wgY << ", " << wgZ << ")\n";
  em.out << "fn " << gk.name << "(\n";
  em.out << "  @builtin(global_invocation_id) tsfg_gid: vec3<u32>,\n";
  em.out << "  @builtin(local_invocation_id) tsfg_lid: vec3<u32>,\n";
  em.out << "  @builtin(workgroup_id) tsfg_wid: vec3<u32>,\n";
  em.out << "  @builtin(local_invocation_index) tsfg_lidx: u32,\n";
  em.out << ") {\n";
  for (const auto &st : fn.body) em.emitStmt(st);
  em.out << "}\n";
  outSource = em.out.str();
  return true;
}

bool emitHlslV3(const HirProgram &prog, const HirFunction &fn, const HirGpuKernel &gk,
                const GpuKernelV3Analysis &analysis, std::string &outSource,
                std::string &errorOut) {
  (void)errorOut;
  TargetEmitter em{prog, fn, gk, analysis, GpuTargetLang::Hlsl};
  em.setup();
  const int32_t wgX = gk.workgroupDims[0] > 0 ? gk.workgroupDims[0] : gk.workgroupSize;
  const int32_t wgY = gk.workgroupDims[1] > 0 ? gk.workgroupDims[1] : 1;
  const int32_t wgZ = gk.workgroupDims[2] > 0 ? gk.workgroupDims[2] : 1;

  std::vector<const HirTypeDecl *> structs;
  std::set<std::string> seen;
  for (const auto &b : analysis.allBindings) em.collectReferencedStructs(b.elementType, structs, seen);
  for (const auto &gs : gk.sharedBuffers) em.collectReferencedStructs(gs.elementType, structs, seen);

  em.out << "// Generated by tsfg Core IR GPU Compute v3 (HLSL SM 6.6 ResourceDescriptorHeap + Root Constants)\n";
  em.out << "// Automatic NonUniformResourceIndex count: " << analysis.nonUniformCount << "\n";
  em.out << "struct IndirectDispatchArgs { uint groupCountX; uint groupCountY; uint groupCountZ; };\n";
  em.out << "IndirectDispatchArgs IndirectDispatchArgs_make(uint x, uint y, uint z) {\n";
  em.out << "  IndirectDispatchArgs a; a.groupCountX = x; a.groupCountY = y; a.groupCountZ = z; return a;\n}\n";
  for (const auto *td : structs) {
    em.out << "struct " << td->name << " {\n";
    for (const auto &f : td->fields) {
      em.out << "  " << mapTypeForTarget(f.type, GpuTargetLang::Hlsl) << " " << f.name << ";\n";
    }
    em.out << "};\n";
  }
  em.out << "\n";
  if (analysis.usesPushConstants) {
    em.out << "ConstantBuffer<" << em.mapTy(analysis.pushConstantElementType)
           << "> tsfg_pc : register(b0); // Root Constants (" << analysis.pushConstantBytes << " B)\n";
  }
  if (analysis.usesBindlessTextures) {
    em.out << "SamplerState tsfg_linear_sampler : register(s0);\n";
  }
  uint32_t uSlot = 0, tSlot = 0, bSlot = analysis.usesPushConstants ? 1u : 0u;
  for (const auto &b : analysis.descriptorBindings) {
    if (b.isBindless) continue;
    if (b.kind == "storage_buffer" && b.access == "readonly") {
      em.out << "StructuredBuffer<" << mapTypeForTarget(b.elementType, GpuTargetLang::Hlsl)
             << "> " << b.name << " : register(t" << tSlot++ << ");\n";
    } else if (b.kind == "storage_buffer") {
      em.out << "RWStructuredBuffer<" << mapTypeForTarget(b.elementType, GpuTargetLang::Hlsl)
             << "> " << b.name << " : register(u" << uSlot++ << ");\n";
    } else {
      em.out << "ConstantBuffer<" << mapTypeForTarget(b.elementType, GpuTargetLang::Hlsl)
             << "> " << b.name << " : register(b" << bSlot++ << ");\n";
    }
  }
  for (const auto &gs : gk.sharedBuffers) {
    em.out << "groupshared " << mapTypeForTarget(gs.elementType, GpuTargetLang::Hlsl)
           << " tsfg_wg_" << gs.name << "[" << gs.count << "];\n";
  }
  em.out << "\n[numthreads(" << wgX << ", " << wgY << ", " << wgZ << ")]\n";
  em.out << "void " << gk.name << "(\n";
  em.out << "    uint3 tsfg_gid : SV_DispatchThreadID,\n";
  em.out << "    uint3 tsfg_lid : SV_GroupThreadID,\n";
  em.out << "    uint3 tsfg_wid : SV_GroupID,\n";
  em.out << "    uint tsfg_lidx : SV_GroupIndex) {\n";
  for (const auto &st : fn.body) em.emitStmt(st);
  em.out << "}\n";
  outSource = em.out.str();
  return true;
}

} // namespace tsfg::unified
