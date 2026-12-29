// SPDX-License-Identifier: MIT
#include "unified-spirv.h"
#include "unified/spirv/spirv-bindless-v3.h"
#include "unified/spirv/spirv-shared-atomics.h"
#include "mlir/Dialect/SPIRV/IR/SPIRVAttributes.h"
#include "mlir/Dialect/SPIRV/IR/SPIRVDialect.h"
#include "mlir/Dialect/SPIRV/IR/SPIRVOps.h"
#include "mlir/Dialect/SPIRV/IR/SPIRVTypes.h"
#include "mlir/IR/Builders.h"
#include "mlir/IR/BuiltinOps.h"
#include "mlir/IR/DialectRegistry.h"
#include "mlir/IR/MLIRContext.h"
#include "mlir/IR/Verifier.h"
#include "mlir/Target/SPIRV/Serialization.h"
#include "llvm/ADT/APFloat.h"
#include "llvm/ADT/APInt.h"
#include "llvm/Support/raw_ostream.h"
#include <cmath>
#include <cstring>
#include <map>
#include <optional>
#include <set>

namespace tsfg::unified {

namespace {

namespace spv = mlir::spirv;

struct SpirvLocal {
  mlir::Value ptr;
  mlir::Type elemType;
  std::string tsfgType;
};

struct SpirvBindingInfo {
  spv::GlobalVariableOp var;
  mlir::Type elemType;
  mlir::Type blockType;
  mlir::Type sampledImageType;
  std::string tsfgElemType;
  std::string addressSpace; // storage_readonly | storage_readwrite | uniform | bindless_buffer_array | bindless_texture_2d_array | push_constant
  uint32_t binding = 0;
  bool isBuffer = false;
  bool isBindless = false;
  bool isBindlessTex = false;
  bool isPushConstant = false;
  const HirTypeDecl *structDecl = nullptr;
};

struct SpirvKernelBuilder {
  const HirProgram &prog;
  const HirFunction &fn;
  const HirGpuKernel &gk;
  const GpuKernelV3Analysis &v3;
  mlir::MLIRContext &ctx;
  mlir::OpBuilder b;
  mlir::Location loc;
  mlir::Type i1Ty, i32Ty, f16Ty, f32Ty;
  mlir::VectorType vec2I32Ty, vec3I32Ty, vec2F32Ty, vec4F32Ty;

  SpirvBuiltinsState builtins;
  SpirvWorkgroupSharedState sharedVars;
  std::map<std::string, SpirvBindingInfo> bindingsByName;
  std::vector<spv::GlobalVariableOp> allModuleGlobals;
  std::map<std::string, SpirvLocal> locals;
  struct SpirvBindlessAlias {
    std::string bindingName;
    mlir::Value slotPtr;
  };
  std::map<const HirStmt *, mlir::Value> aliasSlotVarByDecl;
  std::vector<std::map<std::string, SpirvBindlessAlias>> aliasScopes{1};
  std::vector<std::pair<mlir::Block *, mlir::Block *>> loopBlocks; // {continueBlk, mergeBlk}
  std::string error;

  const SpirvBindlessAlias *lookupBindlessAlias(const std::string &nm) const {
    for (size_t i = aliasScopes.size(); i-- > 0;) {
      auto it = aliasScopes[i].find(nm);
      if (it != aliasScopes[i].end()) return it->second.slotPtr ? &it->second : nullptr;
    }
    return nullptr;
  }

  SpirvBindlessAlias *findBindlessAliasMut(const std::string &nm) {
    for (size_t i = aliasScopes.size(); i-- > 0;) {
      auto it = aliasScopes[i].find(nm);
      if (it != aliasScopes[i].end()) return it->second.slotPtr ? &it->second : nullptr;
    }
    return nullptr;
  }

  SpirvKernelBuilder(const HirProgram &p, const HirFunction &f, const HirGpuKernel &k,
                     const GpuKernelV3Analysis &a, mlir::MLIRContext &c)
      : prog(p), fn(f), gk(k), v3(a), ctx(c), b(&c), loc(b.getUnknownLoc()),
        i1Ty(b.getI1Type()), i32Ty(b.getI32Type()), f16Ty(b.getF16Type()), f32Ty(b.getF32Type()),
        vec2I32Ty(mlir::VectorType::get({2}, b.getI32Type())),
        vec3I32Ty(mlir::VectorType::get({3}, b.getI32Type())),
        vec2F32Ty(mlir::VectorType::get({2}, b.getF32Type())),
        vec4F32Ty(mlir::VectorType::get({4}, b.getF32Type())) {}

  mlir::Type mapElemType(llvm::StringRef tsfgTy, uint32_t &strideOut, bool explicitLayout = true) {
    uint32_t sz = 4, al = 4;
    mlir::Type t = mapSpirvElementType(prog, b, tsfgTy, explicitLayout, sz, al, error);
    if (!t) return nullptr;
    strideOut = (tsfgTy == "f16") ? 2u : spirvAlignedStride(sz, al);
    return t;
  }

  mlir::Type mapLocalType(llvm::StringRef tsfgTy) {
    if (tsfgTy == "bool" || tsfgTy == "boolean") return i1Ty;
    if (tsfgTy == "f16") return f16Ty;
    if (tsfgTy == "f32" || tsfgTy == "f64" || tsfgTy == "number") return f32Ty;
    if (isIntScalarType(tsfgTy)) return i32Ty;
    uint32_t stride = 4;
    return mapElemType(tsfgTy, stride, /*explicitLayout=*/false);
  }

  mlir::Value constI32(int32_t v) {
    return spv::ConstantOp::create(b, loc, i32Ty, b.getI32IntegerAttr(v)).getResult();
  }

  mlir::Value constF32(float v) {
    return spv::ConstantOp::create(b, loc, f32Ty, b.getF32FloatAttr(v)).getResult();
  }

  mlir::Value constBool(bool v) {
    return spv::ConstantOp::create(b, loc, i1Ty, b.getBoolAttr(v)).getResult();
  }

  // Hoist all local variable declarations to function entry block (SPIR-V spec requirement!).
  // `WorkgroupShared<T>` locals bind directly to module-scope `StorageClass::Workgroup` globals.
  void collectLocalVarStmt(const HirStmt &s) {
    if (s.kind == "var" && !s.name.empty()) {
      if (llvm::StringRef(s.type).starts_with("StorageBuffer<") ||
          llvm::StringRef(s.type).starts_with("StorageReadBuffer<")) {
        auto ptrTy = spv::PointerType::get(i32Ty, spv::StorageClass::Function);
        auto varOp = spv::VariableOp::create(b, loc, ptrTy, spv::StorageClass::Function, mlir::Value{});
        aliasSlotVarByDecl[&s] = varOp.getResult();
      } else if (!locals.count(s.name)) {
        if (isWorkgroupSharedType(s.type) || sharedVars.isSharedLocal(s.name) ||
            (s.expr && s.expr->kind == "gpu_shared")) {
          // Bound via `sharedVars`, not a Function-scope variable.
        } else {
          mlir::Type lt = mapLocalType(s.type);
          if (lt) {
            auto ptrTy = spv::PointerType::get(lt, spv::StorageClass::Function);
            auto varOp = spv::VariableOp::create(b, loc, ptrTy, spv::StorageClass::Function, mlir::Value{});
            locals[s.name] = {varOp.getResult(), lt, s.type};
          }
        }
      }
    }
    if (s.init) collectLocalVarStmt(*s.init);
    collectLocalVars(s.thenStmts);
    collectLocalVars(s.elseStmts);
    collectLocalVars(s.body);
    for (const auto &c : s.cases) collectLocalVars(c.body);
  }

  void collectLocalVars(const std::vector<HirStmt> &stmts) {
    for (const auto &s : stmts) collectLocalVarStmt(s);
  }

  mlir::Value coerceValue(mlir::Value val, llvm::StringRef fromTsfg, llvm::StringRef toTsfg) {
    if (!val) return val;
    mlir::Type targetTy = mapLocalType(toTsfg);
    if (!targetTy || val.getType() == targetTy) return val;
    if (val.getType().isF16() && targetTy.isF32()) {
      return spv::FConvertOp::create(b, loc, f32Ty, val).getResult();
    }
    if (val.getType().isF32() && targetTy.isF16()) {
      return spv::FConvertOp::create(b, loc, f16Ty, val).getResult();
    }
    if (val.getType().isInteger(32) && targetTy.isF16()) {
      mlir::Value fv = isSignedIntType(fromTsfg)
                           ? spv::ConvertSToFOp::create(b, loc, f32Ty, val).getResult()
                           : spv::ConvertUToFOp::create(b, loc, f32Ty, val).getResult();
      return spv::FConvertOp::create(b, loc, f16Ty, fv).getResult();
    }
    if (val.getType().isF16() && targetTy.isInteger(32)) {
      mlir::Value fv = spv::FConvertOp::create(b, loc, f32Ty, val).getResult();
      return isSignedIntType(toTsfg) ? spv::ConvertFToSOp::create(b, loc, i32Ty, fv).getResult()
                                     : spv::ConvertFToUOp::create(b, loc, i32Ty, fv).getResult();
    }
    if (val.getType().isInteger(32) && targetTy.isF32()) {
      if (isSignedIntType(fromTsfg)) return spv::ConvertSToFOp::create(b, loc, f32Ty, val).getResult();
      return spv::ConvertUToFOp::create(b, loc, f32Ty, val).getResult();
    }
    if (val.getType().isF32() && targetTy.isInteger(32)) {
      if (isSignedIntType(toTsfg)) return spv::ConvertFToSOp::create(b, loc, i32Ty, val).getResult();
      return spv::ConvertFToUOp::create(b, loc, i32Ty, val).getResult();
    }
    if (val.getType().isInteger(1) && targetTy.isInteger(32)) {
      return spv::SelectOp::create(b, loc, val, constI32(1), constI32(0)).getResult();
    }
    if (val.getType().isInteger(32) && targetTy.isInteger(1)) {
      return spv::INotEqualOp::create(b, loc, val, constI32(0)).getResult();
    }
    if (auto srcSt = llvm::dyn_cast<spv::StructType>(val.getType())) {
      if (auto dstSt = llvm::dyn_cast<spv::StructType>(targetTy);
          dstSt && srcSt.getNumElements() == dstSt.getNumElements()) {
        llvm::SmallVector<mlir::Value, 8> fields;
        for (unsigned i = 0; i < srcSt.getNumElements(); ++i) {
          mlir::Value f = spv::CompositeExtractOp::create(
                              b, loc, val, llvm::ArrayRef<int32_t>{static_cast<int32_t>(i)})
                              .getResult();
          if (f.getType() != dstSt.getElementType(i)) {
            // Recursive re-pack for nested struct / Mat4f arrays
            if (auto sa = llvm::dyn_cast<spv::ArrayType>(f.getType())) {
              if (auto da = llvm::dyn_cast<spv::ArrayType>(dstSt.getElementType(i));
                  da && sa.getNumElements() == da.getNumElements()) {
                llvm::SmallVector<mlir::Value, 4> elems;
                for (unsigned k = 0; k < sa.getNumElements(); ++k) {
                  elems.push_back(spv::CompositeExtractOp::create(
                                      b, loc, f, llvm::ArrayRef<int32_t>{static_cast<int32_t>(k)})
                                      .getResult());
                }
                f = spv::CompositeConstructOp::create(b, loc, da, elems).getResult();
              }
            }
          }
          fields.push_back(f);
        }
        return spv::CompositeConstructOp::create(b, loc, dstSt, fields).getResult();
      }
    }
    if (auto srcArr = llvm::dyn_cast<spv::ArrayType>(val.getType())) {
      if (auto dstArr = llvm::dyn_cast<spv::ArrayType>(targetTy);
          dstArr && srcArr.getNumElements() == dstArr.getNumElements()) {
        llvm::SmallVector<mlir::Value, 4> elems;
        for (unsigned k = 0; k < srcArr.getNumElements(); ++k) {
          elems.push_back(spv::CompositeExtractOp::create(
                              b, loc, val, llvm::ArrayRef<int32_t>{static_cast<int32_t>(k)})
                              .getResult());
        }
        return spv::CompositeConstructOp::create(b, loc, dstArr, elems).getResult();
      }
    }
    return val;
  }

  mlir::Value emitBufferElemPtr(const SpirvBindingInfo &bi, mlir::Value idxVal) {
    auto basePtr = spv::AddressOfOp::create(b, loc, bi.var).getResult();
    auto zero = constI32(0);
    auto elemPtrTy = spv::PointerType::get(bi.elemType, spv::StorageClass::StorageBuffer);
    return spv::AccessChainOp::create(b, loc, elemPtrTy, basePtr, mlir::ValueRange{zero, idxVal}).getResult();
  }

  mlir::Value emitBindlessBufferElemPtr(const SpirvBindingInfo &bi, mlir::Value slotIdx,
                                        mlir::Value elemIdx) {
    auto basePtr = spv::AddressOfOp::create(b, loc, bi.var).getResult();
    auto blockPtrTy = spv::PointerType::get(bi.blockType, spv::StorageClass::StorageBuffer);
    auto slotPtr =
        spv::AccessChainOp::create(b, loc, blockPtrTy, basePtr, mlir::ValueRange{slotIdx})
            .getResult();
    auto elemPtrTy = spv::PointerType::get(bi.elemType, spv::StorageClass::StorageBuffer);
    return spv::AccessChainOp::create(b, loc, elemPtrTy, slotPtr,
                                      mlir::ValueRange{constI32(0), elemIdx})
        .getResult();
  }

  mlir::Value emitUniformPtr(const SpirvBindingInfo &bi) {
    auto basePtr = spv::AddressOfOp::create(b, loc, bi.var).getResult();
    auto zero = constI32(0);
    auto sc = bi.isPushConstant
                  ? spv::StorageClass::PushConstant
                  : ((bi.addressSpace == "uniform") ? spv::StorageClass::Uniform
                                                    : spv::StorageClass::StorageBuffer);
    auto elemPtrTy = spv::PointerType::get(bi.elemType, sc);
    return spv::AccessChainOp::create(b, loc, elemPtrTy, basePtr, mlir::ValueRange{zero}).getResult();
  }

  mlir::Value emitBinary(llvm::StringRef op, llvm::StringRef resTy, llvm::StringRef lhsTsfg,
                         mlir::Value lhs, mlir::Value rhs) {
    if (!lhs || !rhs) return nullptr;
    if (lhs.getType() != rhs.getType()) {
      if (lhs.getType().isF32() && rhs.getType().isInteger(32)) {
        rhs = coerceValue(rhs, "i32", "f32");
      } else if (rhs.getType().isF32() && lhs.getType().isInteger(32)) {
        lhs = coerceValue(lhs, lhsTsfg, "f32");
      }
    }
    const bool isF = lhs.getType().isF32();
    const bool isB = lhs.getType().isInteger(1);
    const bool isSigned = isSignedIntType(lhsTsfg) || isSignedIntType(resTy);

    if (isF) {
      if (op == "+") return spv::FAddOp::create(b, loc, lhs, rhs).getResult();
      if (op == "-") return spv::FSubOp::create(b, loc, lhs, rhs).getResult();
      if (op == "*") return spv::FMulOp::create(b, loc, lhs, rhs).getResult();
      if (op == "/") return spv::FDivOp::create(b, loc, lhs, rhs).getResult();
      if (op == "%") return spv::FRemOp::create(b, loc, lhs, rhs).getResult();
      if (op == "===") return spv::FOrdEqualOp::create(b, loc, lhs, rhs).getResult();
      if (op == "!==") return spv::FOrdNotEqualOp::create(b, loc, lhs, rhs).getResult();
      if (op == "<") return spv::FOrdLessThanOp::create(b, loc, lhs, rhs).getResult();
      if (op == "<=") return spv::FOrdLessThanEqualOp::create(b, loc, lhs, rhs).getResult();
      if (op == ">") return spv::FOrdGreaterThanOp::create(b, loc, lhs, rhs).getResult();
      if (op == ">=") return spv::FOrdGreaterThanEqualOp::create(b, loc, lhs, rhs).getResult();
    } else if (isB) {
      if (op == "&&") return spv::LogicalAndOp::create(b, loc, lhs, rhs).getResult();
      if (op == "||") return spv::LogicalOrOp::create(b, loc, lhs, rhs).getResult();
      if (op == "===") return spv::LogicalEqualOp::create(b, loc, lhs, rhs).getResult();
      if (op == "!==") return spv::LogicalNotEqualOp::create(b, loc, lhs, rhs).getResult();
    } else {
      if (op == "+") return spv::IAddOp::create(b, loc, lhs, rhs).getResult();
      if (op == "-") return spv::ISubOp::create(b, loc, lhs, rhs).getResult();
      if (op == "*") return spv::IMulOp::create(b, loc, lhs, rhs).getResult();
      if (op == "/") return isSigned ? spv::SDivOp::create(b, loc, lhs, rhs).getResult()
                                     : spv::UDivOp::create(b, loc, lhs, rhs).getResult();
      if (op == "%") return isSigned ? spv::SRemOp::create(b, loc, lhs, rhs).getResult()
                                     : spv::UModOp::create(b, loc, lhs, rhs).getResult();
      if (op == "&") return spv::BitwiseAndOp::create(b, loc, lhs, rhs).getResult();
      if (op == "|") return spv::BitwiseOrOp::create(b, loc, lhs, rhs).getResult();
      if (op == "^") return spv::BitwiseXorOp::create(b, loc, lhs, rhs).getResult();
      if (op == "<<") return spv::ShiftLeftLogicalOp::create(b, loc, lhs, rhs).getResult();
      if (op == ">>") return isSigned ? spv::ShiftRightArithmeticOp::create(b, loc, lhs, rhs).getResult()
                                      : spv::ShiftRightLogicalOp::create(b, loc, lhs, rhs).getResult();
      if (op == ">>>") return spv::ShiftRightLogicalOp::create(b, loc, lhs, rhs).getResult();
      if (op == "===") return spv::IEqualOp::create(b, loc, lhs, rhs).getResult();
      if (op == "!==") return spv::INotEqualOp::create(b, loc, lhs, rhs).getResult();
      if (op == "<") return isSigned ? spv::SLessThanOp::create(b, loc, lhs, rhs).getResult()
                                     : spv::ULessThanOp::create(b, loc, lhs, rhs).getResult();
      if (op == "<=") return isSigned ? spv::SLessThanEqualOp::create(b, loc, lhs, rhs).getResult()
                                      : spv::ULessThanEqualOp::create(b, loc, lhs, rhs).getResult();
      if (op == ">") return isSigned ? spv::SGreaterThanOp::create(b, loc, lhs, rhs).getResult()
                                     : spv::UGreaterThanOp::create(b, loc, lhs, rhs).getResult();
      if (op == ">=") return isSigned ? spv::SGreaterThanEqualOp::create(b, loc, lhs, rhs).getResult()
                                      : spv::UGreaterThanEqualOp::create(b, loc, lhs, rhs).getResult();
    }
    error = "[unified-spirv-op] unsupported GPU binary operator '" + op.str() + "'";
    return nullptr;
  }

  mlir::Value lowerExpr(const HirExpr *e) {
    if (!e || !error.empty()) return nullptr;

    if (e->kind == "int_lit") {
      if (e->type == "f32" || e->type == "f64" || e->type == "number") {
        uint32_t bits = parseFloat32Bits(*e);
        float fv = 0.0f;
        std::memcpy(&fv, &bits, sizeof(fv));
        return constF32(fv);
      }
      int32_t v = static_cast<int32_t>(parseInt64Val(e->intVal));
      return constI32(v);
    }
    if (e->kind == "float_lit") {
      uint32_t bits = parseFloat32Bits(*e);
      float fv = 0.0f;
      std::memcpy(&fv, &bits, sizeof(fv));
      return constF32(fv);
    }
    if (e->kind == "bool_lit") {
      return constBool(e->boolVal);
    }
    if (e->kind == "gpu_builtin") {
      bool isVoid = false;
      return builtins.emitBuiltin(e->op, b, loc, isVoid, error);
    }
    if (e->kind == "gpu_shared") {
      // Module-level Workgroup GlobalVariable is already declared; declaration stmt is a no-op.
      return nullptr;
    }
    if (e->kind == "gpu_indirect_args" && e->args.size() == 3) {
      mlir::Value gx = lowerExpr(e->args[0].get());
      mlir::Value gy = lowerExpr(e->args[1].get());
      mlir::Value gz = lowerExpr(e->args[2].get());
      if (!gx || !gy || !gz) return nullptr;
      gx = coerceValue(gx, e->args[0]->type, "u32");
      gy = coerceValue(gy, e->args[1]->type, "u32");
      gz = coerceValue(gz, e->args[2]->type, "u32");
      auto stTy = spv::StructType::get({i32Ty, i32Ty, i32Ty});
      return spv::CompositeConstructOp::create(b, loc, stTy, mlir::ValueRange{gx, gy, gz})
          .getResult();
    }
    if (e->kind == "gpu_subgroup") {
      if (e->op == "gpuSubgroupAdd" && e->args.size() == 1) {
        mlir::Value val = lowerExpr(e->args[0].get());
        if (!val) return nullptr;
        if (val.getType().isF32()) {
          return spv::GroupNonUniformFAddOp::create(
                     b, loc, f32Ty, spv::Scope::Subgroup, spv::GroupOperation::Reduce, val,
                     mlir::Value{})
              .getResult();
        }
        return spv::GroupNonUniformIAddOp::create(
                   b, loc, i32Ty, spv::Scope::Subgroup, spv::GroupOperation::Reduce, val,
                   mlir::Value{})
            .getResult();
      }
      if (e->op == "gpuSubgroupBroadcast" && e->args.size() == 2) {
        mlir::Value val = lowerExpr(e->args[0].get());
        mlir::Value lane = lowerExpr(e->args[1].get());
        if (!val || !lane) return nullptr;
        lane = coerceValue(lane, e->args[1]->type, "u32");
        return spv::GroupNonUniformBroadcastOp::create(
                   b, loc, val.getType(), spv::Scope::Subgroup, val, lane)
            .getResult();
      }
      error = "[unified-spirv-subgroup] unsupported subgroup op '" + e->op + "'";
      return nullptr;
    }
    if (e->kind == "gpu_packed") {
      if (e->op == "unpackHalf2x16" && e->args.size() == 1) {
        mlir::Value a = lowerExpr(e->args[0].get());
        if (!a) return nullptr;
        a = coerceValue(a, e->args[0]->type, "u32");
        return spv::GLUnpackHalf2x16Op::create(b, loc, vec2F32Ty, a).getResult();
      }
      if (e->op == "packHalf2x16" && e->args.size() == 1) {
        mlir::Value a = lowerExpr(e->args[0].get());
        if (!a) return nullptr;
        return spv::GLPackHalf2x16Op::create(b, loc, i32Ty, a).getResult();
      }
      error = "[unified-spirv-packed] unsupported packed op '" + e->op + "'";
      return nullptr;
    }
    if (e->kind == "gpu_tex" && e->receiver && e->receiver->kind == "elem_get" &&
        e->receiver->receiver && e->receiver->receiver->kind == "local" && e->args.size() == 2) {
      auto bit = bindingsByName.find(e->receiver->receiver->name);
      if (bit == bindingsByName.end() || !bit->second.isBindlessTex) {
        error = "[unified-spirv-tex] gpuTexture op requires BindlessTextures2D slot";
        return nullptr;
      }
      mlir::Value slotIdx =
          lowerExpr(!e->receiver->args.empty() ? e->receiver->args[0].get()
                                               : e->receiver->right.get());
      mlir::Value c0 = lowerExpr(e->args[0].get());
      mlir::Value c1 = lowerExpr(e->args[1].get());
      if (!slotIdx || !c0 || !c1) return nullptr;
      slotIdx = coerceValue(slotIdx, "u32", "u32");
      auto basePtr = spv::AddressOfOp::create(b, loc, bit->second.var).getResult();
      auto slotPtrTy = spv::PointerType::get(bit->second.sampledImageType,
                                             spv::StorageClass::UniformConstant);
      auto slotPtr =
          spv::AccessChainOp::create(b, loc, slotPtrTy, basePtr, mlir::ValueRange{slotIdx})
              .getResult();
      auto sampled = spv::LoadOp::create(b, loc, slotPtr).getResult();
      if (e->op == "gpuTextureLoad2D") {
        c0 = coerceValue(c0, e->args[0]->type, "u32");
        c1 = coerceValue(c1, e->args[1]->type, "u32");
        auto imgTy = llvm::cast<spv::SampledImageType>(bit->second.sampledImageType).getImageType();
        auto img = spv::ImageOp::create(b, loc, imgTy, sampled).getResult();
        auto coord =
            spv::CompositeConstructOp::create(b, loc, vec2I32Ty, mlir::ValueRange{c0, c1})
                .getResult();
        return spv::ImageFetchOp::create(b, loc, vec4F32Ty, img, coord,
                                         spv::ImageOperandsAttr{}, mlir::ValueRange{})
            .getResult();
      }
      c0 = coerceValue(c0, e->args[0]->type, "f32");
      c1 = coerceValue(c1, e->args[1]->type, "f32");
      auto uv = spv::CompositeConstructOp::create(b, loc, vec2F32Ty, mlir::ValueRange{c0, c1})
                    .getResult();
      return spv::ImageSampleExplicitLodOp::create(b, loc, vec4F32Ty, sampled, uv,
                                                   spv::ImageOperands::Lod,
                                                   mlir::ValueRange{constF32(0.0f)})
          .getResult();
    }
    if (e->kind == "gpu_atomic") {
      if (!e->receiver) {
        error = "[r11-gpu-atomic-type] gpuAtomic receiver must be a StorageBuffer, BindlessBuffers slot, or WorkgroupShared local";
        return nullptr;
      }
      const size_t wantArgs = (e->op == "gpuAtomicCompareExchange") ? 3u : 2u;
      if (e->args.size() != wantArgs) {
        error = "[r11-gpu-atomic-type] " + e->op + " invalid argument count";
        return nullptr;
      }
      mlir::Value idx = lowerExpr(e->args[0].get());
      if (!idx) return nullptr;
      llvm::SmallVector<mlir::Value, 2> valArgs;
      for (size_t ai = 1; ai < wantArgs; ++ai) {
        if (!e->args[ai]) {
          error = "[r11-gpu-atomic-type] null atomic argument expression";
          return nullptr;
        }
        mlir::Value av = lowerExpr(e->args[ai].get());
        if (!av) return nullptr;
        av = coerceValue(av, e->args[ai]->type, e->ownerType.empty() ? e->type : e->ownerType);
        valArgs.push_back(av);
      }
      mlir::Value elemPtr;
      bool isShared = false;
      std::string elemTsfg;
      if (e->receiver->kind == "elem_get" && e->receiver->receiver && e->receiver->receiver->kind == "local") {
        auto bit = bindingsByName.find(e->receiver->receiver->name);
        if (bit == bindingsByName.end() || !bit->second.isBindless || bit->second.isBindlessTex) {
          error = "[r11-gpu-atomic-type] unresolved bindless atomic target '" + e->receiver->receiver->name + "'";
          return nullptr;
        }
        mlir::Value slotIdx =
            lowerExpr(!e->receiver->args.empty() ? e->receiver->args[0].get() : e->receiver->right.get());
        if (!slotIdx) return nullptr;
        elemPtr = emitBindlessBufferElemPtr(bit->second, slotIdx, idx);
        elemTsfg = bit->second.tsfgElemType;
      } else if (e->receiver->kind == "local") {
        if (const SpirvBindlessAlias *al = lookupBindlessAlias(e->receiver->name)) {
          auto bit = bindingsByName.find(al->bindingName);
          if (bit == bindingsByName.end()) {
            error = "[r11-gpu-atomic-type] unresolved bindless alias binding '" + al->bindingName + "'";
            return nullptr;
          }
          mlir::Value slotVal = spv::LoadOp::create(b, loc, al->slotPtr).getResult();
          elemPtr = emitBindlessBufferElemPtr(bit->second, slotVal, idx);
          elemTsfg = bit->second.tsfgElemType;
        } else if (const auto *si = sharedVars.findByLocal(e->receiver->name)) {
          elemPtr = sharedVars.emitElemPtr(*si, idx, b, loc);
          isShared = true;
          elemTsfg = si->tsfgElemType;
        } else {
          auto bit = bindingsByName.find(e->receiver->name);
          if (bit == bindingsByName.end() || !bit->second.isBuffer) {
            error = "[r11-gpu-atomic-type] unresolved atomic buffer '" + e->receiver->name + "'";
            return nullptr;
          }
          if (bit->second.addressSpace == "storage_readonly") {
            error = "[r11-gpu-atomic-type] cannot run atomic op on StorageReadBuffer '" + bit->first + "'";
            return nullptr;
          }
          elemPtr = emitBufferElemPtr(bit->second, idx);
          elemTsfg = bit->second.tsfgElemType;
        }
      } else {
        error = "[r11-gpu-atomic-type] gpuAtomic receiver must be a StorageBuffer, BindlessBuffers slot, or WorkgroupShared local";
        return nullptr;
      }
      return emitSpirvAtomicOp(e->op, elemTsfg, elemPtr, isShared, valArgs, b, loc, error);
    }
    if (e->kind == "arr_op" && e->op == "length") {
      if (e->receiver && e->receiver->kind == "local") {
        if (const auto *si = sharedVars.findByLocal(e->receiver->name)) {
          return constI32(si->count);
        }
      }
      error = "[unified-spirv-op] unsupported length query in @gpu_kernel";
      return nullptr;
    }
    if (e->kind == "vec_op") {
      auto lowerF32Arg = [&](size_t i) -> mlir::Value {
        if (i >= e->args.size() || !e->args[i]) return nullptr;
        mlir::Value v = lowerExpr(e->args[i].get());
        if (!v) return nullptr;
        return coerceValue(v, e->args[i]->type, "f32");
      };
      if (e->op == "vec2f" && e->args.size() == 2) {
        mlir::Value x = lowerF32Arg(0), y = lowerF32Arg(1);
        if (!x || !y) return nullptr;
        return spv::CompositeConstructOp::create(b, loc, mlir::VectorType::get({2}, f32Ty), mlir::ValueRange{x, y}).getResult();
      }
      if (e->op == "vec3f" && e->args.size() == 3) {
        mlir::Value x = lowerF32Arg(0), y = lowerF32Arg(1), z = lowerF32Arg(2);
        if (!x || !y || !z) return nullptr;
        return spv::CompositeConstructOp::create(b, loc, mlir::VectorType::get({3}, f32Ty), mlir::ValueRange{x, y, z}).getResult();
      }
      if (e->op == "vec4f" && e->args.size() == 4) {
        mlir::Value x = lowerF32Arg(0), y = lowerF32Arg(1), z = lowerF32Arg(2), w = lowerF32Arg(3);
        if (!x || !y || !z || !w) return nullptr;
        return spv::CompositeConstructOp::create(b, loc, mlir::VectorType::get({4}, f32Ty), mlir::ValueRange{x, y, z, w}).getResult();
      }
    }
    if (e->kind == "new") {
      if (const auto *td = prog.findType(e->type)) {
        if ((td->kind == "value" || td->kind == "component") && td->fields.size() == e->args.size()) {
          mlir::Type stTy = mapLocalType(e->type);
          if (!stTy) return nullptr;
          llvm::SmallVector<mlir::Value, 8> fvals;
          for (size_t fi = 0; fi < td->fields.size(); ++fi) {
            if (!e->args[fi]) return nullptr;
            mlir::Value fv = lowerExpr(e->args[fi].get());
            if (!fv) return nullptr;
            fv = coerceValue(fv, e->args[fi]->type, td->fields[fi].type);
            fvals.push_back(fv);
          }
          return spv::CompositeConstructOp::create(b, loc, stTy, fvals).getResult();
        }
      }
    }
    if (e->kind == "local") {
      auto lit = locals.find(e->name);
      if (lit != locals.end()) {
        return spv::LoadOp::create(b, loc, lit->second.ptr).getResult();
      }
      auto bit = bindingsByName.find(e->name);
      if (bit != bindingsByName.end() && !bit->second.isBuffer) {
        auto ptr = emitUniformPtr(bit->second);
        return spv::LoadOp::create(b, loc, ptr).getResult();
      }
      error = "[unified-spirv-local] unresolved GPU identifier '" + e->name + "'";
      return nullptr;
    }
    if (e->kind == "prop_get") {
      // UniformBuffer<T>.value, PushConstants<P>.value, or nested `params.value.field`
      if (e->receiver && e->receiver->kind == "local") {
        auto bit = bindingsByName.find(e->receiver->name);
        if (bit != bindingsByName.end() && !bit->second.isBuffer && !bit->second.isBindless) {
          if (e->name == "value") {
            auto ptr = emitUniformPtr(bit->second);
            return spv::LoadOp::create(b, loc, ptr).getResult();
          }
          if (bit->second.structDecl) {
            auto basePtr = spv::AddressOfOp::create(b, loc, bit->second.var).getResult();
            auto sc = bit->second.isPushConstant
                          ? spv::StorageClass::PushConstant
                          : ((bit->second.addressSpace == "uniform")
                                 ? spv::StorageClass::Uniform
                                 : spv::StorageClass::StorageBuffer);
            uint32_t stride = 4;
            mlir::Type ft = mapElemType(e->type, stride);
            if (!ft) return nullptr;
            auto ptrTy = spv::PointerType::get(ft, sc);
            auto fPtr = spv::AccessChainOp::create(b, 
                             loc, ptrTy, basePtr,
                             mlir::ValueRange{constI32(0), constI32(e->fieldIndex)})
                            .getResult();
            return spv::LoadOp::create(b, loc, fPtr).getResult();
          }
        }
      }
      mlir::Value recvVal = lowerExpr(e->receiver.get());
      if (!recvVal) return nullptr;
      if (llvm::isa<spv::StructType>(recvVal.getType())) {
        return spv::CompositeExtractOp::create(b, loc, recvVal, llvm::ArrayRef<int32_t>{e->fieldIndex}).getResult();
      }
      if (llvm::isa<mlir::VectorType>(recvVal.getType())) {
        int32_t idx = e->fieldIndex;
        if (e->name == "x") idx = 0;
        else if (e->name == "y") idx = 1;
        else if (e->name == "z") idx = 2;
        else if (e->name == "w") idx = 3;
        return spv::CompositeExtractOp::create(b, loc, recvVal, llvm::ArrayRef<int32_t>{idx}).getResult();
      }
      return recvVal;
    }
    if (e->kind == "elem_get") {
      if (e->receiver && e->receiver->kind == "elem_get" && e->receiver->receiver &&
          e->receiver->receiver->kind == "local") {
        auto bit = bindingsByName.find(e->receiver->receiver->name);
        if (bit != bindingsByName.end() && bit->second.isBindless && !bit->second.isBindlessTex) {
          mlir::Value slotIdx =
              lowerExpr(!e->receiver->args.empty() ? e->receiver->args[0].get()
                                                   : e->receiver->right.get());
          mlir::Value elemIdx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->right.get());
          if (!slotIdx || !elemIdx) return nullptr;
          auto elemPtr = emitBindlessBufferElemPtr(bit->second, slotIdx, elemIdx);
          return spv::LoadOp::create(b, loc, elemPtr).getResult();
        }
      }
      if (e->receiver && e->receiver->kind == "local") {
        if (const SpirvBindlessAlias *al = lookupBindlessAlias(e->receiver->name)) {
          auto bit = bindingsByName.find(al->bindingName);
          if (bit != bindingsByName.end()) {
            mlir::Value elemIdx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->right.get());
            if (!elemIdx) return nullptr;
            mlir::Value slotVal = spv::LoadOp::create(b, loc, al->slotPtr).getResult();
            auto elemPtr = emitBindlessBufferElemPtr(bit->second, slotVal, elemIdx);
            return spv::LoadOp::create(b, loc, elemPtr).getResult();
          }
        }
        if (const auto *si = sharedVars.findByLocal(e->receiver->name)) {
          mlir::Value idx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->right.get());
          if (!idx) return nullptr;
          auto elemPtr = sharedVars.emitElemPtr(*si, idx, b, loc);
          return spv::LoadOp::create(b, loc, elemPtr).getResult();
        }
        auto bit = bindingsByName.find(e->receiver->name);
        if (bit != bindingsByName.end() && bit->second.isBuffer) {
          mlir::Value idx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->right.get());
          if (!idx) return nullptr;
          auto elemPtr = emitBufferElemPtr(bit->second, idx);
          return spv::LoadOp::create(b, loc, elemPtr).getResult();
        }
      }
      error = "[unified-spirv-elem] elem_get requires a GPU StorageBuffer/StorageReadBuffer/WorkgroupShared target";
      return nullptr;
    }
    if (e->kind == "elem_set") {
      if (e->receiver && e->receiver->kind == "elem_get" && e->receiver->receiver &&
          e->receiver->receiver->kind == "local") {
        auto bit = bindingsByName.find(e->receiver->receiver->name);
        if (bit != bindingsByName.end() && bit->second.isBindless && !bit->second.isBindlessTex) {
          mlir::Value slotIdx =
              lowerExpr(!e->receiver->args.empty() ? e->receiver->args[0].get()
                                                   : e->receiver->right.get());
          mlir::Value elemIdx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->left.get());
          const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
          mlir::Value rhs = lowerExpr(rhsNode);
          if (!slotIdx || !elemIdx || !rhs) return nullptr;
          auto elemPtr = emitBindlessBufferElemPtr(bit->second, slotIdx, elemIdx);
          if (!e->op.empty() && e->op != "=") {
            std::string binOp = e->op.substr(0, e->op.size() - 1);
            mlir::Value oldVal = spv::LoadOp::create(b, loc, elemPtr).getResult();
            rhs = emitBinary(binOp, bit->second.tsfgElemType, bit->second.tsfgElemType, oldVal, rhs);
            if (!rhs) return nullptr;
          }
          if (rhs.getType() != bit->second.elemType) {
            if (auto srcSt = llvm::dyn_cast<spv::StructType>(rhs.getType())) {
              if (auto dstSt = llvm::dyn_cast<spv::StructType>(bit->second.elemType);
                  dstSt && srcSt.getNumElements() == dstSt.getNumElements()) {
                llvm::SmallVector<mlir::Value, 8> fields;
                for (unsigned i = 0; i < srcSt.getNumElements(); ++i) {
                  fields.push_back(spv::CompositeExtractOp::create(
                                       b, loc, rhs, llvm::ArrayRef<int32_t>{static_cast<int32_t>(i)})
                                       .getResult());
                }
                rhs = spv::CompositeConstructOp::create(b, loc, dstSt, fields).getResult();
              }
            } else {
              rhs = coerceValue(rhs, rhsNode ? rhsNode->type : e->type, bit->second.tsfgElemType);
            }
          }
          spv::StoreOp::create(b, loc, elemPtr, rhs);
          return rhs;
        }
      }
      if (e->receiver && e->receiver->kind == "local") {
        if (const SpirvBindlessAlias *al = lookupBindlessAlias(e->receiver->name)) {
          auto bit = bindingsByName.find(al->bindingName);
          if (bit != bindingsByName.end()) {
            mlir::Value elemIdx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->left.get());
            const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
            mlir::Value rhs = lowerExpr(rhsNode);
            if (!elemIdx || !rhs) return nullptr;
            mlir::Value slotVal = spv::LoadOp::create(b, loc, al->slotPtr).getResult();
            auto elemPtr = emitBindlessBufferElemPtr(bit->second, slotVal, elemIdx);
            if (!e->op.empty() && e->op != "=") {
              std::string binOp = e->op.substr(0, e->op.size() - 1);
              mlir::Value oldVal = spv::LoadOp::create(b, loc, elemPtr).getResult();
              rhs = emitBinary(binOp, bit->second.tsfgElemType, bit->second.tsfgElemType, oldVal, rhs);
              if (!rhs) return nullptr;
            }
            rhs = coerceValue(rhs, rhsNode ? rhsNode->type : e->type, bit->second.tsfgElemType);
            spv::StoreOp::create(b, loc, elemPtr, rhs);
            return rhs;
          }
        }
        if (const auto *si = sharedVars.findByLocal(e->receiver->name)) {
          mlir::Value idx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->left.get());
          const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
          mlir::Value rhs = lowerExpr(rhsNode);
          if (!idx || !rhs) return nullptr;
          auto elemPtr = sharedVars.emitElemPtr(*si, idx, b, loc);
          if (!e->op.empty() && e->op != "=") {
            std::string binOp = e->op.substr(0, e->op.size() - 1);
            mlir::Value oldVal = spv::LoadOp::create(b, loc, elemPtr).getResult();
            rhs = emitBinary(binOp, si->tsfgElemType, si->tsfgElemType, oldVal, rhs);
            if (!rhs) return nullptr;
          }
          rhs = coerceValue(rhs, rhsNode ? rhsNode->type : e->type, si->tsfgElemType);
          spv::StoreOp::create(b, loc, elemPtr, rhs);
          return rhs;
        }
        auto bit = bindingsByName.find(e->receiver->name);
        if (bit != bindingsByName.end() && bit->second.isBuffer) {
          if (bit->second.addressSpace == "storage_readonly") {
            error = "[unified-spirv-readonly] cannot write to StorageReadBuffer '" + bit->first + "'";
            return nullptr;
          }
          mlir::Value idx = lowerExpr(!e->args.empty() ? e->args[0].get() : e->left.get());
          const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
          mlir::Value rhs = lowerExpr(rhsNode);
          if (!idx || !rhs) return nullptr;
          auto elemPtr = emitBufferElemPtr(bit->second, idx);
          if (!e->op.empty() && e->op != "=") {
            std::string binOp = e->op.substr(0, e->op.size() - 1);
            mlir::Value oldVal = spv::LoadOp::create(b, loc, elemPtr).getResult();
            rhs = emitBinary(binOp, bit->second.tsfgElemType, bit->second.tsfgElemType, oldVal, rhs);
            if (!rhs) return nullptr;
          }
          if (rhs.getType() != bit->second.elemType) {
            if (auto srcSt = llvm::dyn_cast<spv::StructType>(rhs.getType())) {
              if (auto dstSt = llvm::dyn_cast<spv::StructType>(bit->second.elemType);
                  dstSt && srcSt.getNumElements() == dstSt.getNumElements()) {
                llvm::SmallVector<mlir::Value, 8> fields;
                for (unsigned i = 0; i < srcSt.getNumElements(); ++i) {
                  mlir::Value f = spv::CompositeExtractOp::create(
                                      b, loc, rhs, llvm::ArrayRef<int32_t>{static_cast<int32_t>(i)})
                                      .getResult();
                  if (auto sa = llvm::dyn_cast<spv::ArrayType>(f.getType())) {
                    if (auto da = llvm::dyn_cast<spv::ArrayType>(dstSt.getElementType(i));
                        da && sa != da && sa.getNumElements() == da.getNumElements()) {
                      llvm::SmallVector<mlir::Value, 4> elems;
                      for (unsigned k = 0; k < sa.getNumElements(); ++k) {
                        elems.push_back(spv::CompositeExtractOp::create(
                                            b, loc, f, llvm::ArrayRef<int32_t>{static_cast<int32_t>(k)})
                                            .getResult());
                      }
                      f = spv::CompositeConstructOp::create(b, loc, da, elems).getResult();
                    }
                  }
                  fields.push_back(f);
                }
                rhs = spv::CompositeConstructOp::create(b, loc, dstSt, fields).getResult();
              }
            } else if (auto srcArr = llvm::dyn_cast<spv::ArrayType>(rhs.getType())) {
              if (auto dstArr = llvm::dyn_cast<spv::ArrayType>(bit->second.elemType);
                  dstArr && srcArr.getNumElements() == dstArr.getNumElements()) {
                llvm::SmallVector<mlir::Value, 4> elems;
                for (unsigned k = 0; k < srcArr.getNumElements(); ++k) {
                  elems.push_back(spv::CompositeExtractOp::create(
                                      b, loc, rhs, llvm::ArrayRef<int32_t>{static_cast<int32_t>(k)})
                                      .getResult());
                }
                rhs = spv::CompositeConstructOp::create(b, loc, dstArr, elems).getResult();
              }
            } else {
              rhs = coerceValue(rhs, rhsNode ? rhsNode->type : e->type, bit->second.tsfgElemType);
            }
          }
          spv::StoreOp::create(b, loc, elemPtr, rhs);
          return rhs;
        }
      }
      error = "[unified-spirv-elem] elem_set requires a GPU StorageBuffer or WorkgroupShared target";
      return nullptr;
    }
    if (e->kind == "unary") {
      if (e->op == "++" || e->op == "--") {
        if (!e->left || e->left->kind != "local" || !locals.count(e->left->name)) {
          error = "[unified-spirv-unary] increment/decrement requires local variable";
          return nullptr;
        }
        const auto &lv = locals[e->left->name];
        mlir::Value oldV = spv::LoadOp::create(b, loc, lv.ptr).getResult();
        mlir::Value one = lv.elemType.isF32() ? constF32(1.0f) : constI32(1);
        mlir::Value newV = emitBinary(e->op == "++" ? "+" : "-", lv.tsfgType, lv.tsfgType, oldV, one);
        if (!newV) return nullptr;
        spv::StoreOp::create(b, loc, lv.ptr, newV);
        return e->prefix ? newV : oldV;
      }
      mlir::Value v = lowerExpr(e->left.get());
      if (!v) return nullptr;
      if (e->op == "-") {
        return v.getType().isF32() ? spv::FNegateOp::create(b, loc, v).getResult()
                                   : spv::SNegateOp::create(b, loc, v).getResult();
      }
      if (e->op == "~") return spv::NotOp::create(b, loc, v).getResult();
      if (e->op == "!") return spv::LogicalNotOp::create(b, loc, v).getResult();
      return v;
    }
    if (e->kind == "binary") {
      mlir::Value l = lowerExpr(e->left.get());
      mlir::Value r = lowerExpr(e->right.get());
      return emitBinary(e->op, e->type, e->left ? e->left->type : e->type, l, r);
    }
    if (e->kind == "ternary") {
      mlir::Value c = lowerExpr(e->cond.get());
      mlir::Value tv = lowerExpr(e->thenExpr.get());
      mlir::Value ev = lowerExpr(e->elseExpr.get());
      if (!c || !tv || !ev) return nullptr;
      return spv::SelectOp::create(b, loc, c, tv, ev).getResult();
    }
    if (e->kind == "assign") {
      if (e->left && e->left->kind == "local") {
        if (SpirvBindlessAlias *dst = findBindlessAliasMut(e->left->name)) {
          if (e->right && e->right->kind == "local") {
            if (const SpirvBindlessAlias *src = lookupBindlessAlias(e->right->name)) {
              mlir::Value sv = spv::LoadOp::create(b, loc, src->slotPtr).getResult();
              spv::StoreOp::create(b, loc, dst->slotPtr, sv);
              dst->bindingName = src->bindingName;
              return sv;
            }
          }
          if (e->right && e->right->kind == "elem_get" && e->right->receiver &&
              e->right->receiver->kind == "local") {
            auto bit = bindingsByName.find(e->right->receiver->name);
            if (bit != bindingsByName.end() && bit->second.isBindless && !bit->second.isBindlessTex) {
              mlir::Value slotVal = lowerExpr(!e->right->args.empty() ? e->right->args[0].get()
                                                                      : e->right->right.get());
              if (!slotVal) return nullptr;
              slotVal = coerceValue(slotVal, "u32", "u32");
              spv::StoreOp::create(b, loc, dst->slotPtr, slotVal);
              dst->bindingName = bit->first;
              return slotVal;
            }
          }
          error = "[unified-spirv-assign] invalid bindless alias assignment to '" + e->left->name + "'";
          return nullptr;
        }
      }
      if (!e->left || e->left->kind != "local" || !locals.count(e->left->name)) {
        error = "[unified-spirv-assign] GPU assignment target must be a local variable";
        return nullptr;
      }
      const auto &lv = locals[e->left->name];
      mlir::Value r = lowerExpr(e->right.get());
      if (!r) return nullptr;
      if (!e->op.empty() && e->op != "=") {
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        mlir::Value cur = spv::LoadOp::create(b, loc, lv.ptr).getResult();
        r = emitBinary(binOp, lv.tsfgType, lv.tsfgType, cur, r);
        if (!r) return nullptr;
      }
      r = coerceValue(r, e->right ? e->right->type : e->type, lv.tsfgType);
      spv::StoreOp::create(b, loc, lv.ptr, r);
      return r;
    }
    if (e->kind == "convert" || e->kind == "cast") {
      mlir::Value src = lowerExpr(e->left.get());
      if (!src) return nullptr;
      if (e->convKind == "reinterpret") {
        mlir::Type dstTy = mapLocalType(e->type);
        if (dstTy && src.getType() != dstTy) {
          return spv::BitcastOp::create(b, loc, dstTy, src).getResult();
        }
        return src;
      }
      return coerceValue(src, e->left ? e->left->type : "", e->type);
    }
    if (e->kind == "math_op") {
      if (e->args.size() >= 1 && e->args[0]) {
        mlir::Value a0Raw = lowerExpr(e->args[0].get());
        if (!a0Raw) return nullptr;
        mlir::Value a0 = coerceValue(a0Raw, e->args[0]->type, "f32");
        if (!a0) return nullptr;
        if (e->op == "abs") return spv::GLFAbsOp::create(b, loc, f32Ty, a0).getResult();
        if (e->op == "sqrt") return spv::GLSqrtOp::create(b, loc, f32Ty, a0).getResult();
        if (e->op == "sin") return spv::GLSinOp::create(b, loc, f32Ty, a0).getResult();
        if (e->op == "cos") return spv::GLCosOp::create(b, loc, f32Ty, a0).getResult();
        if (e->op == "floor") return spv::GLFloorOp::create(b, loc, f32Ty, a0).getResult();
        if (e->op == "ceil") return spv::GLCeilOp::create(b, loc, f32Ty, a0).getResult();
        if (e->op == "exp") return spv::GLExpOp::create(b, loc, f32Ty, a0).getResult();
        if (e->op == "log") return spv::GLLogOp::create(b, loc, f32Ty, a0).getResult();
        if (e->args.size() >= 2 && e->args[1]) {
          mlir::Value a1Raw = lowerExpr(e->args[1].get());
          if (!a1Raw) return nullptr;
          mlir::Value a1 = coerceValue(a1Raw, e->args[1]->type, "f32");
          if (!a1) return nullptr;
          if (e->op == "min") return spv::GLFMinOp::create(b, loc, f32Ty, a0, a1).getResult();
          if (e->op == "max") return spv::GLFMaxOp::create(b, loc, f32Ty, a0, a1).getResult();
          if (e->op == "pow") return spv::GLPowOp::create(b, loc, f32Ty, a0, a1).getResult();
        }
      }
    }
    error = "[unified-spirv-expr] unsupported GPU expression kind '" + e->kind + "'";
    return nullptr;
  }

  bool blockTerminated(mlir::Block *blk) const {
    return blk && !blk->empty() && blk->back().hasTrait<mlir::OpTrait::IsTerminator>();
  }

  bool stmtContainsLoopJump(const HirStmt &s) const {
    if (s.kind == "break" || s.kind == "continue") return true;
    if (s.kind == "while" || s.kind == "for" || s.kind == "do_while") return false;
    if (s.kind == "if") {
      return stmtsContainLoopJump(s.thenStmts) || stmtsContainLoopJump(s.elseStmts);
    }
    if (s.kind == "block" || s.kind == "labeled") {
      return stmtsContainLoopJump(s.body);
    }
    return false;
  }

  bool stmtsContainLoopJump(const std::vector<HirStmt> &stmts) const {
    for (const auto &s : stmts) {
      if (stmtContainsLoopJump(s)) return true;
    }
    return false;
  }

  void lowerStmt(const HirStmt &s) {
    if (!error.empty()) return;
    if (blockTerminated(b.getInsertionBlock())) return;

    if (s.kind == "var") {
      auto svIt = aliasSlotVarByDecl.find(&s);
      if (svIt != aliasSlotVarByDecl.end()) {
        if (s.expr && s.expr->kind == "local") {
          if (const SpirvBindlessAlias *src = lookupBindlessAlias(s.expr->name)) {
            mlir::Value sv = spv::LoadOp::create(b, loc, src->slotPtr).getResult();
            spv::StoreOp::create(b, loc, svIt->second, sv);
            aliasScopes.back()[s.name] = {src->bindingName, svIt->second};
            return;
          }
        }
        if (s.expr && s.expr->kind == "elem_get" && s.expr->receiver && s.expr->receiver->kind == "local") {
          auto bit = bindingsByName.find(s.expr->receiver->name);
          if (bit != bindingsByName.end() && bit->second.isBindless && !bit->second.isBindlessTex) {
            mlir::Value slotVal = lowerExpr(!s.expr->args.empty() ? s.expr->args[0].get() : s.expr->right.get());
            if (!slotVal) return;
            slotVal = coerceValue(slotVal, "u32", "u32");
            spv::StoreOp::create(b, loc, svIt->second, slotVal);
            aliasScopes.back()[s.name] = {bit->first, svIt->second};
            return;
          }
        }
      }
      aliasScopes.back()[s.name] = {}; // shadow any outer bindless alias
      auto lit = locals.find(s.name);
      if (lit != locals.end() && s.expr) {
        mlir::Value val = lowerExpr(s.expr.get());
        if (!val) return;
        val = coerceValue(val, s.expr->type, lit->second.tsfgType);
        spv::StoreOp::create(b, loc, lit->second.ptr, val);
      }
      return;
    }
    if (s.kind == "expr") {
      lowerExpr(s.expr.get());
      return;
    }
    if (s.kind == "block" || s.kind == "labeled") {
      aliasScopes.emplace_back();
      lowerStmts(s.body);
      aliasScopes.pop_back();
      return;
    }
    if (s.kind == "return") {
      spv::ReturnOp::create(b, loc);
      return;
    }
    if (s.kind == "break") {
      if (!loopBlocks.empty()) spv::BranchOp::create(b, loc, loopBlocks.back().second);
      return;
    }
    if (s.kind == "continue") {
      if (!loopBlocks.empty()) spv::BranchOp::create(b, loc, loopBlocks.back().first);
      return;
    }
    if (s.kind == "if") {
      mlir::Value cond = lowerExpr(s.cond.get());
      if (!cond) return;
      cond = coerceValue(cond, s.cond ? s.cond->type : "bool", "bool");

      // When inside a `spirv.mlir.loop` and a branch executes `break` or `continue`,
      // emit flat blocks directly inside the enclosing loop region (before `continueBlk`)
      // so branches target `continueBlk` / `mergeBlk` legally within the SAME MLIR region!
      if (!loopBlocks.empty() &&
          (stmtsContainLoopJump(s.thenStmts) || stmtsContainLoopJump(s.elseStmts))) {
        mlir::Block *continueBlk = loopBlocks.back().first;
        mlir::Region *loopRegion = continueBlk->getParent();
        mlir::Block *thenBlk = new mlir::Block();
        mlir::Block *elseBlk = s.elseStmts.empty() ? nullptr : new mlir::Block();
        mlir::Block *afterIfBlk = new mlir::Block();
        loopRegion->getBlocks().insert(continueBlk->getIterator(), thenBlk);
        if (elseBlk) loopRegion->getBlocks().insert(continueBlk->getIterator(), elseBlk);
        loopRegion->getBlocks().insert(continueBlk->getIterator(), afterIfBlk);

        spv::BranchConditionalOp::create(b, loc, cond, thenBlk, mlir::ValueRange{},
                                           elseBlk ? elseBlk : afterIfBlk, mlir::ValueRange{});

        b.setInsertionPointToStart(thenBlk);
        aliasScopes.emplace_back();
        lowerStmts(s.thenStmts);
        aliasScopes.pop_back();
        if (!error.empty()) return;
        if (!blockTerminated(b.getInsertionBlock())) spv::BranchOp::create(b, loc, afterIfBlk);

        if (elseBlk) {
          b.setInsertionPointToStart(elseBlk);
          aliasScopes.emplace_back();
          lowerStmts(s.elseStmts);
          aliasScopes.pop_back();
          if (!error.empty()) return;
          if (!blockTerminated(b.getInsertionBlock())) spv::BranchOp::create(b, loc, afterIfBlk);
        }

        if (afterIfBlk->use_empty()) {
          // Both branches unconditionally terminated (`break`/`continue`/`return`): drop dead merge block.
          mlir::Block *lastTermBlk = b.getInsertionBlock();
          afterIfBlk->erase();
          b.setInsertionPointToEnd(lastTermBlk);
        } else {
          b.setInsertionPointToStart(afterIfBlk);
        }
        return;
      }

      auto selOp = spv::SelectionOp::create(b, loc, spv::SelectionControl::None);
      selOp.addMergeBlock(b);
      mlir::Block *mergeBlk = selOp.getMergeBlock();
      mlir::Block *headerBlk = new mlir::Block();
      mlir::Block *thenBlk = new mlir::Block();
      mlir::Block *elseBlk = s.elseStmts.empty() ? nullptr : new mlir::Block();
      selOp.getBody().getBlocks().insert(mergeBlk->getIterator(), headerBlk);
      selOp.getBody().getBlocks().insert(mergeBlk->getIterator(), thenBlk);
      if (elseBlk) selOp.getBody().getBlocks().insert(mergeBlk->getIterator(), elseBlk);

      b.setInsertionPointToStart(headerBlk);
      spv::BranchConditionalOp::create(b, loc, cond, thenBlk, mlir::ValueRange{},
                                         elseBlk ? elseBlk : mergeBlk, mlir::ValueRange{});

      b.setInsertionPointToStart(thenBlk);
      aliasScopes.emplace_back();
      lowerStmts(s.thenStmts);
      aliasScopes.pop_back();
      if (!blockTerminated(b.getInsertionBlock())) spv::BranchOp::create(b, loc, mergeBlk);

      if (elseBlk) {
        b.setInsertionPointToStart(elseBlk);
        aliasScopes.emplace_back();
        lowerStmts(s.elseStmts);
        aliasScopes.pop_back();
        if (!blockTerminated(b.getInsertionBlock())) spv::BranchOp::create(b, loc, mergeBlk);
      }

      b.setInsertionPointAfter(selOp);
      return;
    }
    if (s.kind == "while" || s.kind == "for") {
      aliasScopes.emplace_back();
      if (s.kind == "for" && s.init) lowerStmt(*s.init);
      auto loopOp = spv::LoopOp::create(b, loc, spv::LoopControl::None);
      loopOp.addEntryAndMergeBlock(b);
      mlir::Block *entryBlk = loopOp.getEntryBlock();
      mlir::Block *mergeBlk = loopOp.getMergeBlock();
      mlir::Block *headerBlk = new mlir::Block();
      mlir::Block *bodyBlk = new mlir::Block();
      mlir::Block *continueBlk = new mlir::Block();
      loopOp.getBody().getBlocks().insert(mergeBlk->getIterator(), headerBlk);
      loopOp.getBody().getBlocks().insert(mergeBlk->getIterator(), bodyBlk);
      loopOp.getBody().getBlocks().insert(mergeBlk->getIterator(), continueBlk);

      b.setInsertionPointToStart(entryBlk);
      spv::BranchOp::create(b, loc, headerBlk);

      b.setInsertionPointToStart(headerBlk);
      if (s.cond) {
        mlir::Value cond = lowerExpr(s.cond.get());
        if (!cond) { aliasScopes.pop_back(); return; }
        cond = coerceValue(cond, s.cond->type, "bool");
        spv::BranchConditionalOp::create(b, loc, cond, bodyBlk, mlir::ValueRange{},
                                           mergeBlk, mlir::ValueRange{});
      } else {
        spv::BranchOp::create(b, loc, bodyBlk);
      }

      loopBlocks.push_back({continueBlk, mergeBlk});
      b.setInsertionPointToStart(bodyBlk);
      lowerStmts(s.body);
      if (!blockTerminated(b.getInsertionBlock())) spv::BranchOp::create(b, loc, continueBlk);
      loopBlocks.pop_back();

      b.setInsertionPointToStart(continueBlk);
      if (s.update) lowerExpr(s.update.get());
      if (!blockTerminated(b.getInsertionBlock())) spv::BranchOp::create(b, loc, headerBlk);

      b.setInsertionPointAfter(loopOp);
      aliasScopes.pop_back();
      return;
    }
    error = "[unified-spirv-stmt] unsupported GPU statement kind '" + s.kind + "'";
  }

  void lowerStmts(const std::vector<HirStmt> &stmts) {
    for (const auto &s : stmts) {
      lowerStmt(s);
      if (!error.empty()) return;
    }
  }

  bool build(SpirvEmitResult &out) {
    const bool useV3 = v3.usesV3Features;
    llvm::SmallVector<spv::Capability, 8> caps = {spv::Capability::Shader};
    llvm::SmallVector<spv::Extension, 4> exts;
    if (v3.usesBindlessBuffers || v3.usesBindlessTextures) {
      caps.push_back(spv::Capability::RuntimeDescriptorArray);
      caps.push_back(spv::Capability::ShaderNonUniform);
      exts.push_back(spv::Extension::SPV_EXT_descriptor_indexing);
      if (v3.usesBindlessBuffers) {
        caps.push_back(spv::Capability::StorageBufferArrayNonUniformIndexing);
      }
      if (v3.usesBindlessTextures) {
        caps.push_back(spv::Capability::SampledImageArrayNonUniformIndexing);
      }
    }
    if (v3.usesSubgroups) {
      caps.push_back(spv::Capability::GroupNonUniform);
      caps.push_back(spv::Capability::GroupNonUniformArithmetic);
      caps.push_back(spv::Capability::GroupNonUniformBallot);
    }
    if (v3.usesFloat16) {
      caps.push_back(spv::Capability::Float16);
      caps.push_back(spv::Capability::StorageBuffer16BitAccess);
      exts.push_back(spv::Extension::SPV_KHR_16bit_storage);
    }
    const spv::Version spvVer = useV3 ? spv::Version::V_1_5 : spv::Version::V_1_3;
    const auto vce = spv::VerCapExtAttr::get(spvVer, caps, exts, &ctx);
    mlir::OwningOpRef<spv::ModuleOp> mod(spv::ModuleOp::create(
        b, loc, spv::AddressingModel::Logical, spv::MemoryModel::GLSL450,
        std::optional<spv::VerCapExtAttr>(vce), std::nullopt));
    auto &modBody = mod->getBodyRegion().front();
    b.setInsertionPointToStart(&modBody);

    // 1. Declare BuiltIn input variables (`GlobalInvocationId`, `LocalInvocationId`,
    //    `WorkgroupId`, `LocalInvocationIndex`). Unused variables are erased before EntryPoint.
    builtins.declareAll(b, loc);

    // 2. Declare StorageBuffer / Uniform / Bindless descriptor arrays / PushConstants.
    llvm::json::Array bindingsMeta;
    uint32_t nextDescBinding = 0;
    for (const auto &gb : gk.bindings) {
      std::string symName = "tsfg_binding_" + std::to_string(nextDescBinding) + "_" + gb.name;
      if (gb.addressSpace == "bindless_texture_2d_array") {
        auto imgTy = spv::ImageType::get(
            f32Ty, spv::Dim::Dim2D, spv::ImageDepthInfo::NoDepth,
            spv::ImageArrayedInfo::NonArrayed, spv::ImageSamplingInfo::SingleSampled,
            spv::ImageSamplerUseInfo::NeedSampler, spv::ImageFormat::Unknown);
        auto sampledTy = spv::SampledImageType::get(imgTy);
        auto descArrTy = spv::RuntimeArrayType::get(sampledTy);
        auto ptrTy = spv::PointerType::get(descArrTy, spv::StorageClass::UniformConstant);
        uint32_t db = nextDescBinding++;
        auto gv = spv::GlobalVariableOp::create(b, loc, ptrTy, symName, 0u, db);
        allModuleGlobals.push_back(gv);
        bindingsByName[gb.name] = {gv, sampledTy, mlir::Type{}, sampledTy, gb.elementType,
                                   gb.addressSpace, db, false, true, true, false, nullptr};
        bindingsMeta.push_back(llvm::json::Object{
            {"name", gb.name},
            {"set", 0},
            {"binding", static_cast<int64_t>(db)},
            {"addressSpace", gb.addressSpace},
            {"kind", "bindless_texture_2d_array"},
            {"access", "readonly"},
            {"isBindless", true},
            {"nonUniformIndex", v3.nonUniformBindings.count(gb.name) > 0},
            {"elementType", gb.elementType},
        });
        continue;
      }

      uint32_t elemStride = 4;
      mlir::Type elemTy = mapElemType(gb.elementType, elemStride, /*explicitLayout=*/true);
      if (!elemTy) return false;

      if (gb.addressSpace == "push_constant") {
        auto blockTy = spv::StructType::get({elemTy}, {0}, {}, {{spv::Decoration::Block, b.getUnitAttr()}});
        auto ptrTy = spv::PointerType::get(blockTy, spv::StorageClass::PushConstant);
        auto gv = spv::GlobalVariableOp::create(b, loc, ptrTy, "tsfg_pc_" + gb.name,
                                                mlir::FlatSymbolRefAttr{});
        allModuleGlobals.push_back(gv);
        bindingsByName[gb.name] = {gv, elemTy, blockTy, mlir::Type{}, gb.elementType,
                                   gb.addressSpace, 0u, false, false, false, true,
                                   prog.findType(gb.elementType)};
        continue;
      }

      if (gb.addressSpace == "bindless_buffer_array") {
        auto rtArr = spv::RuntimeArrayType::get(elemTy, elemStride);
        auto blockTy = spv::StructType::get({rtArr}, {0}, {}, {{spv::Decoration::Block, b.getUnitAttr()}});
        auto descArrTy = spv::RuntimeArrayType::get(blockTy);
        auto ptrTy = spv::PointerType::get(descArrTy, spv::StorageClass::StorageBuffer);
        uint32_t db = nextDescBinding++;
        auto gv = spv::GlobalVariableOp::create(b, loc, ptrTy, symName, 0u, db);
        allModuleGlobals.push_back(gv);
        bindingsByName[gb.name] = {gv, elemTy, blockTy, mlir::Type{}, gb.elementType,
                                   gb.addressSpace, db, false, true, false, false,
                                   prog.findType(gb.elementType)};
        bindingsMeta.push_back(llvm::json::Object{
            {"name", gb.name},
            {"set", 0},
            {"binding", static_cast<int64_t>(db)},
            {"addressSpace", gb.addressSpace},
            {"kind", "bindless_buffer_array"},
            {"access", "readwrite"},
            {"isBindless", true},
            {"nonUniformIndex", v3.nonUniformBindings.count(gb.name) > 0},
            {"elementType", gb.elementType},
            {"elementStride", static_cast<int64_t>(elemStride)},
        });
        continue;
      }

      bool isBuf = (gb.addressSpace == "storage_readonly" || gb.addressSpace == "storage_readwrite");
      mlir::Type blockTy;
      spv::StorageClass sc;
      if (isBuf) {
        auto rtArr = spv::RuntimeArrayType::get(elemTy, elemStride);
        blockTy = spv::StructType::get({rtArr}, {0}, {}, {{spv::Decoration::Block, b.getUnitAttr()}});
        sc = spv::StorageClass::StorageBuffer;
      } else {
        blockTy = spv::StructType::get({elemTy}, {0}, {}, {{spv::Decoration::Block, b.getUnitAttr()}});
        sc = spv::StorageClass::Uniform;
      }
      auto ptrTy = spv::PointerType::get(blockTy, sc);
      uint32_t db = nextDescBinding++;
      auto gv = spv::GlobalVariableOp::create(b, loc, ptrTy, symName, 0u, db);
      if (gb.addressSpace == "storage_readonly") {
        gv->setAttr("non_writable", b.getUnitAttr());
      }
      allModuleGlobals.push_back(gv);
      bindingsByName[gb.name] = {gv, elemTy, blockTy, mlir::Type{}, gb.elementType,
                                 gb.addressSpace, db, isBuf, false, false, false,
                                 prog.findType(gb.elementType)};
      bindingsMeta.push_back(llvm::json::Object{
          {"name", gb.name},
          {"set", 0},
          {"binding", static_cast<int64_t>(db)},
          {"addressSpace", gb.addressSpace},
          {"kind", isBuf ? "storage_buffer" : "uniform_buffer"},
          {"access", gb.addressSpace == "storage_readwrite" ? "readwrite" : "readonly"},
          {"isBindless", false},
          {"nonUniformIndex", false},
          {"elementType", gb.elementType},
          {"elementStride", static_cast<int64_t>(elemStride)},
      });
    }

    // 2b. Declare StorageClass::Workgroup fixed-length array globals for `declareWorkgroupShared<T>(count)`.
    llvm::json::Array sharedMeta;
    if (!sharedVars.declareGlobals(prog, gk, b, loc, sharedMeta, error)) {
      return false;
    }
    sharedVars.collectLocalBindings(fn.body);

    // 3. Emit kernel entry function.
    auto spvFn = spv::FuncOp::create(b, loc, gk.name, b.getFunctionType({}, {}));
    auto *entryBlk = new mlir::Block();
    spvFn.getBody().push_back(entryBlk);
    b.setInsertionPointToStart(entryBlk);

    // Hoist all function-scope local variables at top of entry block.
    collectLocalVars(fn.body);
    if (!error.empty()) return false;

    // Lower kernel statements.
    lowerStmts(fn.body);
    if (!error.empty()) return false;

    if (!blockTerminated(b.getInsertionBlock())) {
      spv::ReturnOp::create(b, loc);
    }

    // 4. Emit EntryPoint + 3D LocalSize ExecutionMode.
    // SPIR-V 1.4+ requires ALL statically referenced module globals in the EntryPoint interface.
    b.setInsertionPointToEnd(&modBody);
    llvm::SmallVector<mlir::Attribute, 16> iface;
    builtins.finalizeInterface(ctx, iface);
    if (useV3) {
      for (auto gv : allModuleGlobals) {
        iface.push_back(mlir::SymbolRefAttr::get(&ctx, gv.getSymName()));
      }
      for (auto &[sname, sinfo] : sharedVars.bySharedName) {
        (void)sname;
        iface.push_back(mlir::SymbolRefAttr::get(&ctx, sinfo.var.getSymName()));
      }
    }
    const int32_t wgX = gk.workgroupDims[0] > 0 ? gk.workgroupDims[0] : gk.workgroupSize;
    const int32_t wgY = gk.workgroupDims[1] > 0 ? gk.workgroupDims[1] : 1;
    const int32_t wgZ = gk.workgroupDims[2] > 0 ? gk.workgroupDims[2] : 1;
    spv::EntryPointOp::create(b, loc, spv::ExecutionModel::GLCompute, spvFn, iface);
    spv::ExecutionModeOp::create(b, loc, spvFn, spv::ExecutionMode::LocalSize,
                                 llvm::ArrayRef<int32_t>{wgX, wgY, wgZ});

    // 5. Verify genuine MLIR `spirv.module`.
    if (mlir::failed(mlir::verify(mod->getOperation()))) {
      error = "[unified-spirv-verify] MLIR spirv.module verification failed for kernel '" + gk.name + "'";
      return false;
    }

    // Print MLIR SPIR-V text for diagnostics/metadata.
    {
      llvm::raw_string_ostream os(out.spirvMlirText);
      mod->print(os);
      os.flush();
    }

    // 6. Serialize via genuine MLIRSPIRVSerialization (`mlir::spirv::serialize`).
    spv::SerializationOptions serOpts;
    serOpts.emitSymbolName = true;
    serOpts.emitDebugInfo = false;
    serOpts.saveModuleForValidation = false;
    llvm::SmallVector<uint32_t, 0> words;
    if (mlir::failed(spv::serialize(*mod, words, serOpts))) {
      error = "[unified-spirv-serialize] MLIR SPIR-V serialization failed for kernel '" + gk.name + "'";
      return false;
    }
    if (words.empty() || words[0] != 0x07230203u) {
      error = "[unified-spirv-magic] serialized SPIR-V missing magic 0x07230203";
      return false;
    }

    out.words.assign(words.begin(), words.end());
    uint32_t patchedNonUniform = 0;
    if (v3.usesBindlessBuffers || v3.usesBindlessTextures) {
      if (!patchSpirvBinaryNonUniform(out.words, v3.bindlessBindingNames, patchedNonUniform, error)) {
        return false;
      }
    }

    out.kernelName = gk.name;
    out.workgroupSize = wgX * wgY * wgZ;
    out.workgroupDims = {wgX, wgY, wgZ};
    out.totalSharedBytes = gk.totalSharedBytes;
    out.pushConstantBytes = v3.pushConstantBytes;
    out.nonUniformCount = std::max(v3.nonUniformCount, patchedNonUniform);
    out.uniformBindlessCount = v3.uniformBindlessCount;
    out.usesSubgroups = v3.usesSubgroups;
    out.indirectDispatch = v3.indirectDispatch;
    out.webgpuMegaBuffer = v3.webgpuMegaBuffer;
    out.metadata = llvm::json::Object{
        {"family", "tsfg.unified-spirv"},
        {"spirvVersion", useV3 ? "1.5" : "1.3"},
        {"magic", "0x07230203"},
        {"kernel", gk.name},
        {"workgroupSize", llvm::json::Array{wgX, wgY, wgZ}},
        {"workgroupDims", llvm::json::Array{wgX, wgY, wgZ}},
        {"sharedBuffers", std::move(sharedMeta)},
        {"totalSharedBytes", static_cast<int64_t>(gk.totalSharedBytes)},
        {"pushConstantBytes", static_cast<int64_t>(v3.pushConstantBytes)},
        {"usesSubgroups", v3.usesSubgroups},
        {"indirectDispatch", v3.indirectDispatch},
        {"webgpuMegaBuffer", v3.webgpuMegaBuffer},
        {"nonUniformCount", static_cast<int64_t>(out.nonUniformCount)},
        {"uniformBindlessCount", static_cast<int64_t>(v3.uniformBindlessCount)},
        {"spirvNonUniformInjected", static_cast<int64_t>(patchedNonUniform)},
        {"wordCount", static_cast<int64_t>(out.words.size())},
        {"byteSize", static_cast<int64_t>(out.words.size() * 4)},
        {"bindings", std::move(bindingsMeta)},
        {"gpuKernelLayout", buildTmetaGpuKernelV3Json(fn, gk, v3)},
    };
    return true;
  }
};

} // namespace

void registerUnifiedSpirvDialects(mlir::DialectRegistry &registry) {
  registry.insert<spv::SPIRVDialect>();
}

void loadUnifiedSpirvDialects(mlir::MLIRContext &ctx) {
  ctx.getOrLoadDialect<spv::SPIRVDialect>();
}

bool emitUnifiedGpuTargetsWithContext(const HirProgram &prog, llvm::StringRef kernelName,
                                      const GpuTargetSelection &targets,
                                      mlir::MLIRContext &ctx, SpirvEmitResult &out,
                                      std::string &errorOut) {
  const HirFunction *selected = nullptr;
  for (const auto &fn : prog.functions) {
    if (fn.kind != "gpu_kernel" && !fn.gpuKernel.has_value()) continue;
    if (kernelName.empty() || fn.name == kernelName || (fn.gpuKernel && fn.gpuKernel->name == kernelName)) {
      selected = &fn;
      break;
    }
  }
  if (!selected || !selected->gpuKernel.has_value()) {
    errorOut = "[unified-spirv-not-found] no matching @gpu_kernel found in HIR program";
    return false;
  }

  GpuKernelV3Analysis v3;
  std::vector<HirDiagnostic> v3Diags;
  if (!analyzeGpuKernelV3(prog, *selected, targets.wgsl, v3, v3Diags)) {
    std::string msg;
    for (const auto &d : v3Diags) {
      if (!msg.empty()) msg.push_back('\n');
      msg += "[" + d.code + "] " + d.message;
    }
    errorOut = msg.empty() ? "[r11-gpu-v3] GPU Compute v3 analysis failed" : msg;
    return false;
  }

  out = SpirvEmitResult{};
  const auto &gk = *selected->gpuKernel;
  const int32_t wgX = gk.workgroupDims[0] > 0 ? gk.workgroupDims[0] : gk.workgroupSize;
  const int32_t wgY = gk.workgroupDims[1] > 0 ? gk.workgroupDims[1] : 1;
  const int32_t wgZ = gk.workgroupDims[2] > 0 ? gk.workgroupDims[2] : 1;
  out.kernelName = gk.name;
  out.workgroupSize = wgX * wgY * wgZ;
  out.workgroupDims = {wgX, wgY, wgZ};
  out.totalSharedBytes = gk.totalSharedBytes;
  out.pushConstantBytes = v3.pushConstantBytes;
  out.nonUniformCount = v3.nonUniformCount;
  out.uniformBindlessCount = v3.uniformBindlessCount;
  out.usesSubgroups = v3.usesSubgroups;
  out.indirectDispatch = v3.indirectDispatch;
  out.webgpuMegaBuffer = v3.webgpuMegaBuffer;

  if (targets.spirv) {
    SpirvKernelBuilder builder(prog, *selected, gk, v3, ctx);
    if (!builder.build(out)) {
      errorOut = builder.error;
      return false;
    }
  } else {
    out.metadata = llvm::json::Object{
        {"family", "tsfg.unified-spirv"},
        {"kernel", gk.name},
        {"workgroupSize", llvm::json::Array{wgX, wgY, wgZ}},
        {"pushConstantBytes", static_cast<int64_t>(v3.pushConstantBytes)},
        {"usesSubgroups", v3.usesSubgroups},
        {"indirectDispatch", v3.indirectDispatch},
        {"webgpuMegaBuffer", v3.webgpuMegaBuffer},
        {"nonUniformCount", static_cast<int64_t>(v3.nonUniformCount)},
        {"uniformBindlessCount", static_cast<int64_t>(v3.uniformBindlessCount)},
        {"gpuKernelLayout", buildTmetaGpuKernelV3Json(*selected, gk, v3)},
    };
  }

  llvm::json::Array emittedTargets;
  if (targets.spirv) emittedTargets.push_back("spirv");
  if (targets.msl) {
    if (!emitMslV3(prog, *selected, gk, v3, out.mslSource, errorOut)) return false;
    emittedTargets.push_back("msl");
  }
  if (targets.wgsl) {
    if (!emitWgslV3(prog, *selected, gk, v3, out.wgslSource, errorOut)) return false;
    emittedTargets.push_back("wgsl");
  }
  if (targets.hlsl) {
    if (!emitHlslV3(prog, *selected, gk, v3, out.hlslSource, errorOut)) return false;
    emittedTargets.push_back("hlsl");
  }
  if (auto *obj = out.metadata.getAsObject()) {
    (*obj)["targets"] = std::move(emittedTargets);
  }
  return true;
}

bool emitUnifiedSpirvWithContext(const HirProgram &prog, llvm::StringRef kernelName,
                                 mlir::MLIRContext &ctx, SpirvEmitResult &out,
                                 std::string &errorOut) {
  GpuTargetSelection sel;
  sel.spirv = true;
  return emitUnifiedGpuTargetsWithContext(prog, kernelName, sel, ctx, out, errorOut);
}

bool emitUnifiedGpuTargets(const HirProgram &prog, llvm::StringRef kernelName,
                           const GpuTargetSelection &targets,
                           SpirvEmitResult &out, std::string &errorOut) {
  mlir::DialectRegistry registry;
  registerUnifiedSpirvDialects(registry);
  mlir::MLIRContext ctx(registry);
  ctx.disableMultithreading();
  loadUnifiedSpirvDialects(ctx);
  return emitUnifiedGpuTargetsWithContext(prog, kernelName, targets, ctx, out, errorOut);
}

bool emitUnifiedSpirv(const HirProgram &prog, llvm::StringRef kernelName,
                      SpirvEmitResult &out, std::string &errorOut) {
  GpuTargetSelection sel;
  sel.spirv = true;
  return emitUnifiedGpuTargets(prog, kernelName, sel, out, errorOut);
}

} // namespace tsfg::unified
