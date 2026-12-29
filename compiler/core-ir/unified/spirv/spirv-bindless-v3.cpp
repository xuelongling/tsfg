// SPDX-License-Identifier: MIT
#include "spirv-bindless-v3.h"
#include "spirv-shared-atomics.h"
#include <algorithm>
#include <cstring>
#include <unordered_map>
#include <unordered_set>

namespace tsfg::unified {

namespace {

constexpr uint32_t kSpvDecorationNonUniform = 5300u;

void addV3Diag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
               std::string msg, const HirSpan &span) {
  HirDiagnostic d;
  d.code = code.str();
  d.ruleId = "r01-gpu";
  d.phase = "semantic";
  d.severity = "error";
  d.message = std::move(msg);
  d.span = span;
  diags.push_back(std::move(d));
}

llvm::StringRef stripTypeDecorations(llvm::StringRef raw) {
  llvm::StringRef s = raw.trim();
  size_t colon = s.rfind(':');
  if (colon != llvm::StringRef::npos) s = s.drop_front(colon + 1);
  size_t lt = s.find('<');
  if (lt != llvm::StringRef::npos) s = s.take_front(lt);
  size_t gen = s.find("__");
  if (gen != llvm::StringRef::npos && gen > 0) s = s.take_front(gen);
  return s;
}

std::string unwrapBindingName(const HirExpr *e) {
  while (e) {
    if (e->kind == "local") return e->name;
    if ((e->kind == "cast" || e->kind == "convert" || e->kind == "non_null") && e->left) {
      e = e->left.get();
      continue;
    }
    break;
  }
  return "";
}

bool isDivergentBuiltinOp(llvm::StringRef op) {
  return op == "gpuGlobalInvocationIdX" || op == "gpuGlobalInvocationIdY" ||
         op == "gpuGlobalInvocationIdZ" || op == "gpuLocalInvocationIdX" ||
         op == "gpuLocalInvocationIdY" || op == "gpuLocalInvocationIdZ" ||
         op == "gpuWorkgroupIdX" || op == "gpuWorkgroupIdY" ||
         op == "gpuWorkgroupIdZ" || op == "gpuLocalInvocationIndex";
}

bool isUniformAddressSpace(llvm::StringRef as) {
  return as == "uniform" || as == "push_constant";
}

struct DivergenceAnalyzer {
  const HirProgram &prog;
  const HirFunction &fn;
  const HirGpuKernel &gk;
  GpuKernelV3Analysis &analysis;
  std::vector<HirDiagnostic> &diags;

  std::map<std::string, const GpuBindingLayoutV3 *> bindingsByName;
  std::vector<std::map<std::string, std::set<const GpuBindingLayoutV3 *>>> aliasScopes{1};
  std::set<std::string> writtenBindlessBindings;
  std::map<std::string, bool> varDivergent;
  int controlDivergentDepth = 0;
  int controlBranchDepth = 0;
  bool recordResults = false;
  bool changed = false;

  const std::set<const GpuBindingLayoutV3 *> *lookupAliasSet(const std::string &nm) const {
    for (size_t i = aliasScopes.size(); i-- > 0;) {
      auto it = aliasScopes[i].find(nm);
      if (it != aliasScopes[i].end()) return &it->second;
    }
    return nullptr;
  }

  std::map<std::string, std::set<const GpuBindingLayoutV3 *>> *findAliasScopeMut(const std::string &nm) {
    for (size_t i = aliasScopes.size(); i-- > 0;) {
      if (aliasScopes[i].count(nm)) return &aliasScopes[i];
    }
    return nullptr;
  }

  void setVarDiv(const std::string &name, bool div) {
    if (name.empty()) return;
    auto it = varDivergent.find(name);
    if (it == varDivergent.end()) {
      varDivergent[name] = div;
      changed = true;
    } else if (div && !it->second) {
      it->second = true;
      changed = true;
    }
  }

  bool isBindlessArrayReceiver(const HirExpr *recv, const GpuBindingLayoutV3 **outBinding = nullptr) const {
    if (!recv) return false;
    std::string nm = unwrapBindingName(recv);
    if (!nm.empty()) {
      if (lookupAliasSet(nm) != nullptr) {
        return false; // local alias holds a single resolved buffer handle, not the descriptor array
      }
      auto it = bindingsByName.find(nm);
      if (it != bindingsByName.end() && it->second->isBindless) {
        if (outBinding) *outBinding = it->second;
        return true;
      }
    }
    if (isBindlessBuffersType(recv->type) || isBindlessTextures2DType(recv->type)) {
      if (outBinding) *outBinding = nullptr;
      return true;
    }
    return false;
  }

  std::set<const GpuBindingLayoutV3 *> resolveBindlessHandleBindings(const HirExpr *e) const {
    std::set<const GpuBindingLayoutV3 *> out;
    const GpuBindingLayoutV3 *bl = nullptr;
    if (isBindlessHandleExpr(e, &bl)) {
      if (bl) out.insert(bl);
      return out;
    }
    std::string nm = unwrapBindingName(e);
    if (!nm.empty()) {
      if (const auto *aset = lookupAliasSet(nm)) {
        out.insert(aset->begin(), aset->end());
      }
    }
    return out;
  }

  bool isBindlessHandleExpr(const HirExpr *e, const GpuBindingLayoutV3 **outBinding = nullptr) const {
    if (!e || e->kind != "elem_get") return false;
    return isBindlessArrayReceiver(e->receiver.get(), outBinding);
  }

  bool evalExpr(const HirExpr *e) {
    if (!e) return false;

    if (e->type == "f16" || e->ownerType == "f16") {
      analysis.usesFloat16 = true;
    }
    if (e->kind == "gpu_subgroup") analysis.usesSubgroups = true;
    if (e->kind == "gpu_packed") analysis.usesPackedHalf = true;
    if (e->kind == "gpu_indirect_args" || isIndirectDispatchArgsType(e->type)) {
      analysis.indirectDispatch = true;
    }

    if (recordResults) {
      if (e->kind == "call") {
        llvm::StringRef cname = e->name;
        if (cname.empty()) {
          size_t col = e->target.rfind(':');
          cname = (col == llvm::StringRef::npos) ? llvm::StringRef(e->target)
                                                  : llvm::StringRef(e->target).drop_front(col + 1);
        }
        if (isForbiddenBdaIntrinsicV3(cname)) {
          addV3Diag(diags, "r11-gpu-forbid-bda",
                    "@gpu_kernel '" + fn.name + "' forbids raw 64-bit BDA pointer intrinsic '" +
                        cname.str() + "'",
                    e->span);
        }
      }
      if ((e->kind == "convert" || e->kind == "cast") && isForbiddenBdaTypeNameV3(e->type)) {
        addV3Diag(diags, "r11-gpu-forbid-bda",
                  "@gpu_kernel '" + fn.name + "' forbids casting to raw 64-bit BDA pointer type '" +
                      e->type + "'",
                  e->span);
      }
      if (e->kind == "binary" && (e->op == "+" || e->op == "-") &&
          ((e->left && isForbiddenBdaTypeNameV3(e->left->type)) ||
           (e->right && isForbiddenBdaTypeNameV3(e->right->type)))) {
        addV3Diag(diags, "r11-gpu-forbid-bda",
                  "@gpu_kernel '" + fn.name + "' forbids pointer arithmetic on raw 64-bit BDA pointer",
                  e->span);
      }
    }

    if (e->kind == "int_lit" || e->kind == "float_lit" || e->kind == "bool_lit") {
      return false;
    }
    if (e->kind == "gpu_builtin") {
      return isDivergentBuiltinOp(e->op);
    }
    if (e->kind == "local") {
      auto bit = bindingsByName.find(e->name);
      if (bit != bindingsByName.end()) {
        return !isUniformAddressSpace(bit->second->addressSpace);
      }
      auto vit = varDivergent.find(e->name);
      return vit != varDivergent.end() ? vit->second : false;
    }
    if (e->kind == "prop_get") {
      bool recvDiv = evalExpr(e->receiver.get());
      if (e->receiver && e->receiver->kind == "local") {
        auto bit = bindingsByName.find(e->receiver->name);
        if (bit != bindingsByName.end() && isUniformAddressSpace(bit->second->addressSpace)) {
          return false;
        }
      }
      return recvDiv;
    }
    if (e->kind == "elem_get" || e->kind == "elem_set") {
      const HirExpr *idxExpr = !e->args.empty() ? e->args[0].get()
                                                : (e->kind == "elem_get" ? e->right.get() : e->left.get());
      bool idxDiv = evalExpr(idxExpr);
      bool rhsDiv = false;
      if (e->kind == "elem_set") {
        const HirExpr *rhsExpr = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
        rhsDiv = evalExpr(rhsExpr);
      }

      const GpuBindingLayoutV3 *bindlessBind = nullptr;
      if (isBindlessArrayReceiver(e->receiver.get(), &bindlessBind)) {
        if (recordResults && idxExpr &&
            (idxExpr->type == "u64" || idxExpr->type == "i64" ||
             idxExpr->type == "usize" || idxExpr->type == "isize" ||
             isForbiddenBdaTypeNameV3(idxExpr->type))) {
          addV3Diag(diags, "r11-gpu-forbid-bda",
                    "@gpu_kernel '" + fn.name + "' forbids 64-bit / BDA Bindless index type '" +
                        idxExpr->type + "'",
                    idxExpr->span);
        }
        bool divergent = (controlDivergentDepth > 0) || idxDiv;
        if (recordResults) {
          analysis.exprIsDivergentBindless[e] = divergent;
          if (divergent) {
            analysis.nonUniformCount++;
            if (bindlessBind) {
              analysis.nonUniformBindings.insert(bindlessBind->name);
            }
          } else {
            analysis.uniformBindlessCount++;
          }
        }
        return true; // buffer/texture loads are treated as thread-varying sources
      }

      // Nested `chunks[chunkId][elemIdx]` or aliased `b[elemIdx]` (where `b = chunks[chunkId]`).
      auto aliasBinds = resolveBindlessHandleBindings(e->receiver.get());
      if (!aliasBinds.empty()) {
        if (e->receiver && e->receiver->kind == "elem_get") {
          evalExpr(e->receiver.get());
        }
        if (e->kind == "elem_set") {
          for (const GpuBindingLayoutV3 *ab : aliasBinds) {
            if (writtenBindlessBindings.insert(ab->name).second) changed = true;
          }
          if (isIndirectDispatchArgsType(e->type)) {
            analysis.indirectDispatch = true;
          }
        }
        (void)rhsDiv;
        return true;
      }

      if (isBindlessHandleExpr(e->receiver.get(), &bindlessBind)) {
        evalExpr(e->receiver.get());
        if (e->kind == "elem_set" && isIndirectDispatchArgsType(e->type)) {
          analysis.indirectDispatch = true;
        }
        (void)rhsDiv;
        return true;
      }

      bool recvDiv = evalExpr(e->receiver.get());
      if (e->kind == "elem_set" && e->receiver && e->receiver->kind == "local") {
        auto bit = bindingsByName.find(e->receiver->name);
        if (bit != bindingsByName.end() && isIndirectDispatchArgsType(bit->second->elementType)) {
          analysis.indirectDispatch = true;
        }
      }
      return recvDiv || idxDiv || rhsDiv || (controlDivergentDepth > 0);
    }
    if (e->kind == "assign") {
      auto rhsBinds = resolveBindlessHandleBindings(e->right.get());
      bool rDiv = evalExpr(e->right.get());
      bool total = rDiv || (controlDivergentDepth > 0);
      if (e->left && e->left->kind == "local") {
        setVarDiv(e->left->name, total);
        if (!rhsBinds.empty()) {
          if (auto *sc = findAliasScopeMut(e->left->name)) {
            auto &dst = (*sc)[e->left->name];
            if (controlBranchDepth == 0) {
              if (dst != rhsBinds) { dst = std::move(rhsBinds); changed = true; }
            } else {
              size_t before = dst.size();
              dst.insert(rhsBinds.begin(), rhsBinds.end());
              if (dst.size() != before) changed = true;
            }
          } else {
            aliasScopes.back()[e->left->name] = std::move(rhsBinds);
            changed = true;
          }
        }
      }
      return total;
    }
    if (e->kind == "gpu_atomic" || e->kind == "gpu_subgroup") {
      if (e->kind == "gpu_atomic") {
        for (const GpuBindingLayoutV3 *ab : resolveBindlessHandleBindings(e->receiver.get())) {
          if (writtenBindlessBindings.insert(ab->name).second) changed = true;
        }
      }
      evalExpr(e->receiver.get());
      for (const auto &a : e->args) evalExpr(a.get());
      return true;
    }
    if (e->kind == "gpu_tex") {
      evalExpr(e->receiver.get());
      for (const auto &a : e->args) evalExpr(a.get());
      return true;
    }
    if (e->kind == "unary" || e->kind == "convert" || e->kind == "cast") {
      return evalExpr(e->left.get());
    }
    if (e->kind == "binary") {
      bool l = evalExpr(e->left.get());
      bool r = evalExpr(e->right.get());
      return l || r;
    }
    if (e->kind == "ternary") {
      bool c = evalExpr(e->cond.get());
      bool t = evalExpr(e->thenExpr.get());
      bool el = evalExpr(e->elseExpr.get());
      return c || t || el;
    }
    bool any = false;
    any |= evalExpr(e->left.get());
    any |= evalExpr(e->right.get());
    any |= evalExpr(e->cond.get());
    any |= evalExpr(e->thenExpr.get());
    any |= evalExpr(e->elseExpr.get());
    any |= evalExpr(e->receiver.get());
    for (const auto &a : e->args) any |= evalExpr(a.get());
    for (const auto &p : e->props) any |= evalExpr(p.value.get());
    return any;
  }

  void evalStmt(const HirStmt &s) {
    if (s.kind == "var") {
      if (recordResults && isForbiddenBdaTypeNameV3(s.type)) {
        addV3Diag(diags, "r11-gpu-forbid-bda",
                  "@gpu_kernel '" + fn.name + "' forbids raw 64-bit BDA pointer local '" +
                      s.name + "'",
                  s.span);
      }
      if (s.type == "f16") analysis.usesFloat16 = true;
      if (s.expr) {
        auto bls = resolveBindlessHandleBindings(s.expr.get());
        aliasScopes.back()[s.name] = std::move(bls);
      } else {
        aliasScopes.back()[s.name] = {};
      }
      bool rhsDiv = s.expr ? evalExpr(s.expr.get()) : false;
      setVarDiv(s.name, rhsDiv || (controlDivergentDepth > 0));
      return;
    }
    if (s.kind == "expr") {
      evalExpr(s.expr.get());
      return;
    }
    if (s.kind == "block" || s.kind == "labeled") {
      aliasScopes.emplace_back();
      for (const auto &st : s.body) evalStmt(st);
      aliasScopes.pop_back();
      return;
    }
    if (s.kind == "if") {
      bool condDiv = evalExpr(s.cond.get());
      if (condDiv) controlDivergentDepth++;
      controlBranchDepth++;
      aliasScopes.emplace_back();
      for (const auto &st : s.thenStmts) evalStmt(st);
      aliasScopes.pop_back();
      aliasScopes.emplace_back();
      for (const auto &st : s.elseStmts) evalStmt(st);
      aliasScopes.pop_back();
      controlBranchDepth--;
      if (condDiv) controlDivergentDepth--;
      return;
    }
    if (s.kind == "while" || s.kind == "for" || s.kind == "do_while") {
      aliasScopes.emplace_back();
      if (s.init) evalStmt(*s.init);
      bool condDiv = evalExpr(s.cond.get());
      if (condDiv) controlDivergentDepth++;
      controlBranchDepth++;
      for (const auto &st : s.body) evalStmt(st);
      evalExpr(s.update.get());
      controlBranchDepth--;
      if (condDiv) controlDivergentDepth--;
      aliasScopes.pop_back();
      return;
    }
    if (s.kind == "return") {
      evalExpr(s.expr.get());
      return;
    }
  }
};

// --- SPIR-V Binary Word-Stream NonUniform Injector ---

uint32_t spirvWordAt(const std::vector<uint32_t> &w, size_t idx) {
  return idx < w.size() ? w[idx] : 0u;
}

std::string decodeSpirvLiteralString(const std::vector<uint32_t> &words, size_t start, size_t end) {
  std::string out;
  for (size_t i = start; i < end; ++i) {
    uint32_t word = words[i];
    for (int b = 0; b < 4; ++b) {
      char ch = static_cast<char>((word >> (b * 8)) & 0xFFu);
      if (ch == '\0') return out;
      out.push_back(ch);
    }
  }
  return out;
}

void appendSpirvLiteralString(std::vector<uint32_t> &dst, llvm::StringRef str) {
  size_t len = str.size() + 1;
  size_t nwords = (len + 3) / 4;
  for (size_t i = 0; i < nwords; ++i) {
    uint32_t word = 0;
    for (size_t b = 0; b < 4; ++b) {
      size_t idx = i * 4 + b;
      if (idx < str.size()) {
        word |= static_cast<uint32_t>(static_cast<uint8_t>(str[idx])) << (b * 8);
      }
    }
    dst.push_back(word);
  }
}

bool isDivergentSpirvOpcode(uint16_t op) {
  // OpAtomic* (227..241) and OpGroupNonUniform* (333..368)
  return (op >= 227 && op <= 241) || (op >= 333 && op <= 368);
}

bool isValuePropagatingSpirvOpcode(uint16_t op) {
  // ExtInst, CompositeConstruct/Extract, VectorShuffle, Conversions, Arithmetic, Logic, Select, Phi
  return op == 12 || op == 79 || op == 80 || op == 81 ||
         (op >= 109 && op <= 207) || op == 169 || op == 245;
}

} // namespace

bool isBindlessBuffersType(llvm::StringRef t) {
  return t.starts_with("BindlessBuffers<") && t.ends_with(">");
}

bool isBindlessTextures2DType(llvm::StringRef t) {
  return t.starts_with("BindlessTextures2D<") && t.ends_with(">");
}

bool isPushConstantsType(llvm::StringRef t) {
  return t.starts_with("PushConstants<") && t.ends_with(">");
}

bool isGpuTexture2DType(llvm::StringRef t) {
  return t.starts_with("GpuTexture2D<") && t.ends_with(">");
}

bool isIndirectDispatchArgsType(llvm::StringRef t) {
  return t == "IndirectDispatchArgs";
}

bool isGpuV3AddressSpace(llvm::StringRef addrSpace) {
  return addrSpace == "bindless_buffer_array" ||
         addrSpace == "bindless_texture_2d_array" ||
         addrSpace == "push_constant";
}

bool isForbiddenBdaTypeNameV3(llvm::StringRef raw) {
  llvm::StringRef clean = stripTypeDecorations(raw);
  return clean == "GpuPointer" || clean == "DevicePointer" || clean == "DevicePtr" ||
         clean == "RawPointer" || clean == "RawPtr" || clean == "BufferDeviceAddress" ||
         clean == "PhysicalStorageBuffer" || clean == "Pointer" ||
         clean == "bda" || clean == "BDA";
}

bool isForbiddenBdaIntrinsicV3(llvm::StringRef name) {
  return name == "gpuLoadPtr" || name == "gpuStorePtr" || name == "bdaLoad" ||
         name == "bdaStore" || name == "gpuPtrOffset" || name == "gpuPtrAdd" ||
         name == "ptrAdd";
}

bool isWebGpuTargetTriple(llvm::StringRef target) {
  std::string tl = target.lower();
  return llvm::StringRef(tl).starts_with("wasm32") ||
         tl.find("webgpu") != std::string::npos ||
         tl.find("wgsl") != std::string::npos;
}

bool computeGpuElemLayoutV3(const HirProgram &prog, llvm::StringRef tsfgTy,
                            uint32_t &sizeOut, uint32_t &alignOut,
                            std::set<std::string> &visiting) {
  if (tsfgTy == "f16") {
    sizeOut = 2;
    alignOut = 2;
    return true;
  }
  if (tsfgTy == "IndirectDispatchArgs") {
    sizeOut = 12;
    alignOut = 4;
    return true;
  }
  if (computeGpuElemLayout(prog, tsfgTy, sizeOut, alignOut, visiting)) {
    return true;
  }
  const auto *td = prog.findType(tsfgTy);
  if (!td || (td->kind != "value" && td->kind != "component") || td->fields.empty()) {
    return false;
  }
  if (visiting.count(td->id)) return false;
  visiting.insert(td->id);
  uint32_t off = 0;
  uint32_t maxAlign = 2;
  for (const auto &f : td->fields) {
    uint32_t fsz = 0, fal = 0;
    if (!computeGpuElemLayoutV3(prog, f.type, fsz, fal, visiting)) {
      visiting.erase(td->id);
      return false;
    }
    off = (off + fal - 1) & ~(fal - 1);
    off += fsz;
    if (fal > maxAlign) maxAlign = fal;
  }
  visiting.erase(td->id);
  if (maxAlign < 4) maxAlign = 4;
  sizeOut = (off + maxAlign - 1) & ~(maxAlign - 1);
  alignOut = maxAlign;
  return true;
}

bool analyzeGpuKernelV3(const HirProgram &prog, const HirFunction &fn,
                        bool wantWgslTarget, GpuKernelV3Analysis &out,
                        std::vector<HirDiagnostic> &diags) {
  out = GpuKernelV3Analysis{};
  if (!fn.gpuKernel.has_value()) {
    return true;
  }
  const auto &gk = *fn.gpuKernel;
  const size_t startDiags = diags.size();

  for (const auto &m : fn.markers) {
    if (m == "gpu_indirect") out.indirectDispatch = true;
    if (m == "gpu_nondeterministic") out.usesV3Features = true;
  }

  const bool rejectTexForWebGpu = wantWgslTarget || isWebGpuTargetTriple(prog.target);
  int32_t nextDescBinding = 0;

  for (const auto &gb : gk.bindings) {
    if (isForbiddenBdaTypeNameV3(gb.elementType)) {
      addV3Diag(diags, "r11-gpu-forbid-bda",
                "@gpu_kernel '" + fn.name + "' binding '" + gb.name +
                    "' forbids raw 64-bit BDA pointer element type '" + gb.elementType + "'",
                fn.span);
      continue;
    }

    GpuBindingLayoutV3 lay;
    lay.paramIndex = gb.paramIndex;
    lay.name = gb.name;
    lay.addressSpace = gb.addressSpace;
    lay.elementType = gb.elementType;

    std::set<std::string> visiting;
    uint32_t sz = 4, al = 4;
    if (computeGpuElemLayoutV3(prog, gb.elementType, sz, al, visiting)) {
      lay.elementStride = (gb.elementType == "f16") ? 2u : spirvAlignedStride(sz, al);
    }
    if (gb.elementType == "f16") {
      out.usesFloat16 = true;
      out.usesV3Features = true;
    }
    if (isIndirectDispatchArgsType(gb.elementType)) {
      out.indirectDispatch = true;
      out.usesV3Features = true;
    }

    if (gb.addressSpace == "push_constant") {
      lay.binding = -1;
      lay.kind = "uniform_buffer";
      lay.access = "readonly";
      lay.isPushConstant = true;
      out.usesPushConstants = true;
      out.usesV3Features = true;
      out.pushConstantName = gb.name;
      out.pushConstantElementType = gb.elementType;
      uint32_t aligned = (sz + 3u) & ~3u;
      if (aligned > kMaxGpuPushConstantBytes) {
        addV3Diag(diags, "r11-gpu-push-constant-limit",
                  "@gpu_kernel '" + fn.name + "' PushConstants '" + gb.elementType +
                      "' size " + std::to_string(aligned) + " bytes exceeds 128 byte limit",
                  fn.span);
      }
      out.pushConstantBytes = std::max(out.pushConstantBytes, aligned);
      out.allBindings.push_back(std::move(lay));
      continue;
    }

    lay.binding = nextDescBinding++;
    if (gb.addressSpace == "bindless_buffer_array") {
      lay.kind = "bindless_buffer_array";
      lay.access = "readwrite";
      lay.isBindless = true;
      out.usesBindlessBuffers = true;
      out.usesV3Features = true;
      out.bindlessBindingNames.insert(gb.name);
    } else if (gb.addressSpace == "bindless_texture_2d_array") {
      lay.kind = "bindless_texture_2d_array";
      lay.access = "readonly";
      lay.isBindless = true;
      out.usesBindlessTextures = true;
      out.usesV3Features = true;
      out.bindlessBindingNames.insert(gb.name);
      if (rejectTexForWebGpu) {
        addV3Diag(diags, "r11-gpu-webgpu-no-bindless-textures",
                  "@gpu_kernel '" + fn.name + "' BindlessTextures2D '" + gb.name +
                      "' is rejected for WebGPU 1.0 / WGSL target (buffer-only Mega-Buffer fallback supported)",
                  fn.span);
      }
    } else if (gb.addressSpace == "storage_readonly") {
      lay.kind = "storage_buffer";
      lay.access = "readonly";
    } else if (gb.addressSpace == "storage_readwrite") {
      lay.kind = "storage_buffer";
      lay.access = "readwrite";
    } else {
      lay.kind = "uniform_buffer";
      lay.access = "readonly";
    }
    out.descriptorBindings.push_back(lay);
    out.allBindings.push_back(std::move(lay));
  }

  out.webgpuMegaBuffer = out.usesBindlessBuffers && !out.usesBindlessTextures;

  // Forward fixed-point divergence dataflow analysis over `fn.body`.
  DivergenceAnalyzer analyzer{prog, fn, gk, out, diags};
  for (const auto &lay : out.allBindings) {
    analyzer.bindingsByName[lay.name] = &lay;
  }
  for (int iter = 0; iter < 8; ++iter) {
    analyzer.changed = false;
    analyzer.controlDivergentDepth = 0;
    analyzer.controlBranchDepth = 0;
    analyzer.aliasScopes.assign(1, {});
    for (const auto &st : fn.body) analyzer.evalStmt(st);
    if (!analyzer.changed) break;
  }
  analyzer.recordResults = true;
  analyzer.controlDivergentDepth = 0;
  analyzer.controlBranchDepth = 0;
  analyzer.aliasScopes.assign(1, {});
  for (const auto &st : fn.body) analyzer.evalStmt(st);

  for (auto &lay : out.descriptorBindings) {
    lay.nonUniformIndex = out.nonUniformBindings.count(lay.name) > 0;
    if (lay.kind == "bindless_buffer_array" && !analyzer.writtenBindlessBindings.count(lay.name)) {
      lay.access = "readonly";
    }
  }
  for (auto &lay : out.allBindings) {
    lay.nonUniformIndex = out.nonUniformBindings.count(lay.name) > 0;
    if (lay.kind == "bindless_buffer_array" && !analyzer.writtenBindlessBindings.count(lay.name)) {
      lay.access = "readonly";
    }
  }
  if (out.usesSubgroups || out.usesFloat16 || out.usesPackedHalf || out.indirectDispatch) {
    out.usesV3Features = true;
  }

  return diags.size() == startDiags;
}

void verifyGpuKernelV3(const HirProgram &prog, const HirFunction &fn,
                       bool wantWgslTarget, std::vector<HirDiagnostic> &diags) {
  if (!fn.gpuKernel.has_value()) return;
  GpuKernelV3Analysis unused;
  (void)analyzeGpuKernelV3(prog, fn, wantWgslTarget, unused, diags);
}

bool patchSpirvBinaryNonUniform(std::vector<uint32_t> &words,
                                const std::set<std::string> &bindlessBindingNames,
                                uint32_t &nonUniformDecoratedOut,
                                std::string &errorOut) {
  nonUniformDecoratedOut = 0;
  if (words.size() < 5 || words[0] != 0x07230203u) {
    errorOut = "[unified-spirv-patch] invalid SPIR-V header magic";
    return false;
  }

  struct InstRef {
    size_t offset;
    uint16_t count;
    uint16_t op;
  };
  std::vector<InstRef> insts;
  size_t pos = 5;
  while (pos < words.size()) {
    uint32_t hdr = words[pos];
    uint16_t count = static_cast<uint16_t>(hdr >> 16);
    uint16_t op = static_cast<uint16_t>(hdr & 0xFFFFu);
    if (count == 0 || pos + count > words.size()) {
      errorOut = "[unified-spirv-patch] truncated SPIR-V instruction stream";
      return false;
    }
    insts.push_back({pos, count, op});
    pos += count;
  }

  std::unordered_set<uint32_t> existingCaps;
  std::unordered_set<std::string> existingExts;
  std::unordered_map<uint32_t, std::string> opNames;
  std::unordered_map<uint32_t, uint32_t> builtInByVar;
  std::unordered_set<uint32_t> existingNonUniform;
  std::unordered_map<uint32_t, uint32_t> rtArrayElemType;
  std::unordered_map<uint32_t, std::pair<uint32_t, uint32_t>> ptrTypeInfo; // id -> (sc, pointee)
  std::unordered_map<uint32_t, std::pair<uint32_t, uint32_t>> varInfo;     // id -> (typeId, sc)
  std::unordered_map<uint32_t, std::vector<uint32_t>> structMembers;
  std::unordered_set<uint32_t> blockDecorated;
  std::unordered_set<uint32_t> imageOrSampledTypes;
  std::unordered_set<uint32_t> bindlessBufVars;
  std::unordered_set<uint32_t> bindlessTexVars;

  size_t afterCaps = 5;
  size_t afterExts = 5;
  size_t afterDecorations = 5;
  bool seenExt = false;
  bool seenDecorate = false;

  for (const auto &ir : insts) {
    if (ir.op == 17 && ir.count >= 2) { // OpCapability
      existingCaps.insert(words[ir.offset + 1]);
      afterCaps = ir.offset + ir.count;
      if (!seenExt) afterExts = afterCaps;
      if (!seenDecorate) afterDecorations = afterCaps;
    } else if (ir.op == 10 && ir.count >= 2) { // OpExtension
      existingExts.insert(decodeSpirvLiteralString(words, ir.offset + 1, ir.offset + ir.count));
      seenExt = true;
      afterExts = ir.offset + ir.count;
      if (!seenDecorate) afterDecorations = afterExts;
    } else if (ir.op == 5 && ir.count >= 3) { // OpName
      opNames[words[ir.offset + 1]] = decodeSpirvLiteralString(words, ir.offset + 2, ir.offset + ir.count);
      if (!seenDecorate) afterDecorations = ir.offset + ir.count;
    } else if (ir.op == 71 || ir.op == 72) { // OpDecorate / OpMemberDecorate
      seenDecorate = true;
      afterDecorations = ir.offset + ir.count;
      if (ir.op == 71 && ir.count >= 3) {
        uint32_t target = words[ir.offset + 1];
        uint32_t dec = words[ir.offset + 2];
        if (dec == 11 && ir.count >= 4) { // BuiltIn
          builtInByVar[target] = words[ir.offset + 3];
        } else if (dec == 2) { // Block
          blockDecorated.insert(target);
        } else if (dec == kSpvDecorationNonUniform) { // NonUniform
          existingNonUniform.insert(target);
        }
      }
    } else if (ir.op == 11 || ir.op == 14 || ir.op == 15 || ir.op == 16 || ir.op == 3 || ir.op == 6) {
      if (!seenDecorate) afterDecorations = ir.offset + ir.count;
    } else if (ir.op == 25 || ir.op == 27) { // OpTypeImage / OpTypeSampledImage
      if (ir.count >= 2) imageOrSampledTypes.insert(words[ir.offset + 1]);
    } else if (ir.op == 29 && ir.count >= 3) { // OpTypeRuntimeArray
      rtArrayElemType[words[ir.offset + 1]] = words[ir.offset + 2];
    } else if (ir.op == 30 && ir.count >= 2) { // OpTypeStruct
      uint32_t stId = words[ir.offset + 1];
      auto &mv = structMembers[stId];
      for (uint16_t k = 2; k < ir.count; ++k) mv.push_back(words[ir.offset + k]);
    } else if (ir.op == 32 && ir.count >= 4) { // OpTypePointer
      ptrTypeInfo[words[ir.offset + 1]] = {words[ir.offset + 2], words[ir.offset + 3]};
    } else if (ir.op == 59 && ir.count >= 4) { // OpVariable
      varInfo[words[ir.offset + 2]] = {words[ir.offset + 1], words[ir.offset + 3]};
    }
  }

  // Classify bindless RuntimeDescriptorArray global variables.
  for (const auto &[vid, info] : varInfo) {
    uint32_t sc = info.second;
    auto pit = ptrTypeInfo.find(info.first);
    if (pit == ptrTypeInfo.end()) continue;
    uint32_t pointee = pit->second.second;
    bool isRtArr = rtArrayElemType.count(pointee) > 0;
    if (!isRtArr) continue;
    if (sc == 12 /* StorageBuffer */) {
      bindlessBufVars.insert(vid);
    } else if (sc == 0 /* UniformConstant */) {
      uint32_t elemT = rtArrayElemType[pointee];
      if (imageOrSampledTypes.count(elemT) > 0) {
        bindlessTexVars.insert(vid);
      }
    }
    auto nit = opNames.find(vid);
    if (nit != opNames.end()) {
      for (const auto &bn : bindlessBindingNames) {
        if (nit->second.find(bn) != std::string::npos) {
          if (sc == 0) bindlessTexVars.insert(vid);
          else bindlessBufVars.insert(vid);
        }
      }
    }
  }

  if (bindlessBufVars.empty() && bindlessTexVars.empty()) {
    return true;
  }

  // Compute exact divergent SSA IDs via forward fixed-point dataflow across the instruction stream.
  std::unordered_set<uint32_t> divergentIds;
  std::unordered_set<uint32_t> divergentBindlessTexPtrs;
  std::unordered_set<uint32_t> injectNonUniformIds;

  auto isDivergentBuiltInVar = [&](uint32_t id) -> bool {
    auto it = builtInByVar.find(id);
    if (it == builtInByVar.end()) return false;
    uint32_t bi = it->second;
    // WorkgroupId=26, LocalInvocationId=27, GlobalInvocationId=28, LocalInvocationIndex=29
    return bi == 26 || bi == 27 || bi == 28 || bi == 29;
  };

  for (int iter = 0; iter < 8; ++iter) {
    bool ch = false;
    auto markDiv = [&](uint32_t id) {
      if (id != 0 && divergentIds.insert(id).second) ch = true;
    };

    // Track basic-block conditional divergence via a stack of SelectionMerge / LoopMerge frames.
    struct CtrlFrame {
      uint32_t mergeBlock = 0;
      bool divergent = false;
    };
    std::unordered_map<uint32_t, bool> blockDiv;
    std::vector<CtrlFrame> ctrlStack;
    uint32_t curBlock = 0;

    for (const auto &ir : insts) {
      if (ir.op == 248 && ir.count >= 2) { // OpLabel
        curBlock = words[ir.offset + 1];
        while (!ctrlStack.empty() && ctrlStack.back().mergeBlock == curBlock) {
          ctrlStack.pop_back();
        }
      } else if ((ir.op == 246 || ir.op == 247) && ir.count >= 2) { // LoopMerge / SelectionMerge
        ctrlStack.push_back({words[ir.offset + 1], false});
      } else if (ir.op == 250 && ir.count >= 4) { // OpBranchConditional
        uint32_t condId = words[ir.offset + 1];
        if (divergentIds.count(condId) > 0) {
          if (!ctrlStack.empty()) ctrlStack.back().divergent = true;
          blockDiv[words[ir.offset + 2]] = true;
          blockDiv[words[ir.offset + 3]] = true;
        }
      } else if (ir.op == 251 && ir.count >= 3) { // OpSwitch
        uint32_t selId = words[ir.offset + 1];
        if (divergentIds.count(selId) > 0) {
          if (!ctrlStack.empty()) ctrlStack.back().divergent = true;
          blockDiv[words[ir.offset + 2]] = true;
          for (uint16_t k = 4; k < ir.count; k += 2) {
            blockDiv[words[ir.offset + k]] = true;
          }
        }
      }

      bool inDivCtrl = (blockDiv.count(curBlock) > 0);
      if (!inDivCtrl) {
        for (const auto &cf : ctrlStack) {
          if (cf.divergent) {
            inDivCtrl = true;
            break;
          }
        }
      }

      if (ir.op == 62 && ir.count >= 3) { // OpStore %ptr %obj
        uint32_t ptr = words[ir.offset + 1];
        uint32_t obj = words[ir.offset + 2];
        if (inDivCtrl || divergentIds.count(obj) > 0) {
          markDiv(ptr);
        }
      } else if (ir.op == 61 && ir.count >= 4) { // OpLoad %type %res %ptr
        uint32_t res = words[ir.offset + 2];
        uint32_t ptr = words[ir.offset + 3];
        if (isDivergentBuiltInVar(ptr) || divergentIds.count(ptr) > 0) {
          markDiv(res);
        } else if (auto vit = varInfo.find(ptr); vit != varInfo.end()) {
          uint32_t sc = vit->second.second;
          if (sc == 12 /* StorageBuffer */ || sc == 4 /* Workgroup */) {
            markDiv(res);
          }
        }
        if (divergentBindlessTexPtrs.count(ptr) > 0) {
          injectNonUniformIds.insert(res);
          markDiv(res);
        }
      } else if ((ir.op == 65 || ir.op == 66) && ir.count >= 5) { // OpAccessChain / InBounds
        uint32_t res = words[ir.offset + 2];
        uint32_t base = words[ir.offset + 3];
        uint32_t firstIdx = words[ir.offset + 4];
        bool idxDiv = inDivCtrl || (divergentIds.count(firstIdx) > 0);
        if (bindlessBufVars.count(base) > 0 || bindlessTexVars.count(base) > 0) {
          if (idxDiv) {
            injectNonUniformIds.insert(res);
            markDiv(res);
            if (bindlessTexVars.count(base) > 0) {
              divergentBindlessTexPtrs.insert(res);
            }
          }
        } else {
          for (uint16_t k = 3; k < ir.count; ++k) {
            if (divergentIds.count(words[ir.offset + k]) > 0) {
              markDiv(res);
              break;
            }
          }
          if (inDivCtrl) markDiv(res);
        }
      } else if (ir.op == 87 || ir.op == 88 || ir.op == 95) { // ImageSample/ImageFetch
        if (ir.count >= 4) {
          uint32_t res = words[ir.offset + 2];
          markDiv(res);
        }
      } else if (isDivergentSpirvOpcode(ir.op) && ir.count >= 3) {
        markDiv(words[ir.offset + 2]);
      } else if (isValuePropagatingSpirvOpcode(ir.op) && ir.count >= 4) {
        uint32_t res = words[ir.offset + 2];
        for (uint16_t k = 3; k < ir.count; ++k) {
          if (divergentIds.count(words[ir.offset + k]) > 0) {
            markDiv(res);
            break;
          }
        }
      }
    }
    if (!ch) break;
  }

  // Build list of new instructions to splice cleanly.
  std::vector<uint32_t> newCaps;
  auto pushCap = [&](uint32_t cap) {
    if (!existingCaps.count(cap)) {
      newCaps.push_back((2u << 16) | 17u);
      newCaps.push_back(cap);
      existingCaps.insert(cap);
    }
  };
  if (!bindlessBufVars.empty() || !bindlessTexVars.empty()) {
    pushCap(5302u); // RuntimeDescriptorArray
    pushCap(5301u); // ShaderNonUniform
  }
  if (!bindlessBufVars.empty()) {
    pushCap(5308u); // StorageBufferArrayNonUniformIndexing
  }
  if (!bindlessTexVars.empty()) {
    pushCap(5307u); // SampledImageArrayNonUniformIndexing
  }

  std::vector<uint32_t> newExts;
  if (!existingExts.count("SPV_EXT_descriptor_indexing")) {
    std::vector<uint32_t> extWords;
    appendSpirvLiteralString(extWords, "SPV_EXT_descriptor_indexing");
    newExts.push_back((static_cast<uint32_t>(1 + extWords.size()) << 16) | 10u);
    newExts.insert(newExts.end(), extWords.begin(), extWords.end());
  }

  std::vector<uint32_t> sortedInject(injectNonUniformIds.begin(), injectNonUniformIds.end());
  std::sort(sortedInject.begin(), sortedInject.end());
  std::vector<uint32_t> newDecs;
  for (uint32_t id : sortedInject) {
    if (!existingNonUniform.count(id)) {
      newDecs.push_back((3u << 16) | 71u); // OpDecorate
      newDecs.push_back(id);
      newDecs.push_back(kSpvDecorationNonUniform); // NonUniform
      nonUniformDecoratedOut++;
    }
  }

  // Identify any inner struct types mistakenly decorated with Block by MLIR serializer
  // inside another Block-decorated outer struct (illegal in Vulkan SPIR-V).
  std::unordered_set<uint32_t> dropNestedBlockIds;
  for (uint32_t outerId : blockDecorated) {
    auto sit = structMembers.find(outerId);
    if (sit == structMembers.end()) continue;
    for (uint32_t m : sit->second) {
      uint32_t unwrapped = m;
      auto rtit = rtArrayElemType.find(unwrapped);
      if (rtit != rtArrayElemType.end()) unwrapped = rtit->second;
      if (blockDecorated.count(unwrapped) && unwrapped != outerId) {
        dropNestedBlockIds.insert(unwrapped);
      }
    }
  }

  if (newCaps.empty() && newExts.empty() && newDecs.empty() && dropNestedBlockIds.empty()) {
    return true;
  }

  std::vector<uint32_t> out;
  out.reserve(words.size() + newCaps.size() + newExts.size() + newDecs.size());
  // Upgrade to SPIR-V 1.5 when descriptor indexing / NonUniform is injected.
  out.insert(out.end(), words.begin(), words.begin() + 5);
  if (out[1] < 0x00010500u) {
    out[1] = 0x00010500u;
  }

  auto emitRangeFiltered = [&](size_t from, size_t to) {
    size_t p = from;
    while (p < to) {
      uint16_t wc = static_cast<uint16_t>(words[p] >> 16);
      uint16_t op = static_cast<uint16_t>(words[p] & 0xFFFFu);
      if (wc == 0 || p + wc > to) break;
      if (op == 71 && wc == 3 && words[p + 2] == 2u && dropNestedBlockIds.count(words[p + 1])) {
        p += wc;
        continue;
      }
      out.insert(out.end(), words.begin() + p, words.begin() + p + wc);
      p += wc;
    }
  };
  emitRangeFiltered(5, afterCaps);
  out.insert(out.end(), newCaps.begin(), newCaps.end());
  emitRangeFiltered(afterCaps, afterExts);
  out.insert(out.end(), newExts.begin(), newExts.end());
  emitRangeFiltered(afterExts, afterDecorations);
  out.insert(out.end(), newDecs.begin(), newDecs.end());
  emitRangeFiltered(afterDecorations, words.size());

  words.swap(out);
  return true;
}

llvm::json::Object buildTmetaGpuKernelV3Json(const HirFunction &fn,
                                             const HirGpuKernel &gk,
                                             const GpuKernelV3Analysis &analysis) {
  const int32_t wgX = gk.workgroupDims[0] > 0 ? gk.workgroupDims[0] : gk.workgroupSize;
  const int32_t wgY = gk.workgroupDims[1] > 0 ? gk.workgroupDims[1] : 1;
  const int32_t wgZ = gk.workgroupDims[2] > 0 ? gk.workgroupDims[2] : 1;

  std::vector<GpuBindingLayoutV3> sorted = analysis.descriptorBindings;
  std::sort(sorted.begin(), sorted.end(), [](const GpuBindingLayoutV3 &a, const GpuBindingLayoutV3 &b) {
    return a.binding < b.binding;
  });

  llvm::json::Array binds;
  for (const auto &b : sorted) {
    binds.push_back(llvm::json::Object{
        {"binding", static_cast<int64_t>(b.binding)},
        {"name", b.name},
        {"kind", b.kind},
        {"access", b.access},
        {"isBindless", b.isBindless},
        {"nonUniformIndex", b.nonUniformIndex},
    });
  }

  (void)fn;
  return llvm::json::Object{
      {"name", gk.name},
      {"workgroupSize", llvm::json::Array{wgX, wgY, wgZ}},
      {"pushConstantBytes", static_cast<int64_t>(analysis.pushConstantBytes)},
      {"usesSubgroups", analysis.usesSubgroups},
      {"indirectDispatch", analysis.indirectDispatch},
      {"webgpuMegaBuffer", analysis.webgpuMegaBuffer},
      {"bindings", std::move(binds)},
  };
}

} // namespace tsfg::unified
