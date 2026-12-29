// SPDX-License-Identifier: MIT
// Native LLVM IR -> MC ObjectFile Hot-Patch Host Shim (`TSFG_EMIT_AOT_ENTRY_HOT`)
// and Shared-Library Harness (`TSFG_EMIT_AOT_ENTRY_DLL`) Emitter.
#include "c-abi/aot-entry-emit.h"
#include "unified/aot/aot-loop-simd.h"
#include "unified/aot/aot-module-ctx.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Target/TargetMachine.h"
#include "llvm/Target/TargetOptions.h"
#include "llvm/TargetParser/Triple.h"
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified::cabi {

namespace {

constexpr const char *kShimCpuBaseline = "x86-64-v2";
constexpr const char *kShimFeaturesV2 = "-avx,-avx2,-avx512f,-fma,-fma4";
constexpr const char *kShimFeaturesWasm32 =
    "+simd128,+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,-relaxed-simd,-reference-types,-multivalue";
constexpr uint32_t kHostApiFnCount = 102u;
constexpr uint32_t kHotModuleDescMagic = 0x54534647u; // 'TSFG'
constexpr uint32_t kHotModuleDescVersion = 1u;

struct ShimExport {
  std::string name;
  std::string safeSym;
  std::string hotSym;
  std::vector<std::string> paramTypes;
  std::string returnType;
};

std::vector<ShimExport> collectShimExports(const HirProgram &prog,
                                           const std::vector<std::string> &emitOnlyFnIds) {
  std::set<std::string> filter(emitOnlyFnIds.begin(), emitOnlyFnIds.end());
  std::vector<ShimExport> out;
  for (const auto &[expName, targetId] : prog.exports) {
    auto fit = prog.fnIndexById.find(targetId);
    if (fit == prog.fnIndexById.end()) continue;
    const auto &hf = prog.functions[fit->second];
    if (hf.kind == "gpu_kernel") continue;
    if (!filter.empty() && !filter.count(hf.id) && !filter.count(hf.name) &&
        !filter.count(expName) && !filter.count(std::to_string(fit->second))) {
      continue;
    }
    ShimExport se;
    se.name = expName;
    se.safeSym = aot::sanitizeSym(expName);
    se.hotSym = "tsfg_hot_" + se.safeSym;
    for (const auto &p : hf.params) se.paramTypes.push_back(p.type);
    se.returnType = hf.returnType;
    out.push_back(std::move(se));
  }
  return out;
}

uint64_t computeTotalGlobals(const HirProgram &prog) {
  uint64_t count = static_cast<uint64_t>(prog.globals.size());
  for (const auto &g : prog.globals) {
    if (g.slotIndex >= 0 && static_cast<uint64_t>(g.slotIndex) + 1ULL > count) {
      count = static_cast<uint64_t>(g.slotIndex) + 1ULL;
    }
  }
  for (const auto &td : prog.types) {
    count += static_cast<uint64_t>(td.staticFields.size());
  }
  return count;
}

void markExported(llvm::GlobalValue *gv, bool isWin64) {
  if (isWin64) {
    gv->setDLLStorageClass(llvm::GlobalValue::DLLExportStorageClass);
  } else {
    gv->setVisibility(llvm::GlobalValue::DefaultVisibility);
  }
}

bool emitModuleToObjectBytes(llvm::Module &mod, const AotEntryEmitOptions &opts,
                             std::vector<uint8_t> &outObjBytes, std::string &errorOut) {
  ensureLlvmX86TargetsInitialized();
  const std::string normTriple = normalizeAotTargetTriple(opts.targetTriple);
  const bool isWasm = aot::isWasm32Triple(normTriple);
  const bool isAArch64 = aot::isAArch64Triple(normTriple);
  if (isWasm) {
    ensureLlvmWebAssemblyTargetsInitialized();
  }
  if (isAArch64) {
    ensureLlvmAArch64TargetsInitialized();
  }
  llvm::Triple triple(normTriple);
  mod.setTargetTriple(triple);

  std::string targetErr;
  const auto *targetInfo = llvm::TargetRegistry::lookupTarget(triple, targetErr);
  if (!targetInfo) {
    errorOut = "[aot-shim-target] " + targetErr;
    return false;
  }

  const char *cpu = isWasm ? "mvp" : (isAArch64 ? aot::kIsaCpuAArch64 : kShimCpuBaseline);
  std::string featuresStr =
      isWasm ? std::string(kShimFeaturesWasm32)
             : (isAArch64 ? std::string(aot::kIsaFeaturesAArch64) : std::string(kShimFeaturesV2));
  if (isWasm && opts.wasmAtomics) {
    featuresStr += ",+atomics";
  }
  const char *features = featuresStr.c_str();

  llvm::TargetOptions tOpts;
  tOpts.AllowFPOpFusion = llvm::FPOpFusion::Strict;
  tOpts.NoInfsFPMath = false;
  tOpts.NoNaNsFPMath = false;
  tOpts.NoSignedZerosFPMath = false;
  auto cgOpt = (opts.optLevel >= 2) ? llvm::CodeGenOptLevel::Default : llvm::CodeGenOptLevel::None;
  std::unique_ptr<llvm::TargetMachine> tm(
      isWasm
          ? targetInfo->createTargetMachine(triple, cpu, features, tOpts,
                                            opts.wasmPic ? llvm::Reloc::PIC_ : llvm::Reloc::Static,
                                            std::nullopt, cgOpt)
          : targetInfo->createTargetMachine(triple, cpu, features, tOpts,
                                            llvm::Reloc::PIC_, llvm::CodeModel::Small, cgOpt));
  if (!tm) {
    errorOut = "[aot-shim-tm] failed to create TargetMachine for " + normTriple;
    return false;
  }
  mod.setDataLayout(tm->createDataLayout());

  for (auto &f : mod) {
    if (f.isDeclaration()) continue;
    f.addFnAttr("target-cpu", cpu);
    f.addFnAttr("target-features", features);
    f.addFnAttr("no-trapping-math", "true");
    f.addFnAttr("fp-contract", "off");
  }

  std::string verifyMsg;
  llvm::raw_string_ostream verifyOs(verifyMsg);
  if (llvm::verifyModule(mod, &verifyOs)) {
    verifyOs.flush();
    errorOut = "[aot-shim-verify] LLVM IR verification failed: " + verifyMsg;
    return false;
  }

  llvm::SmallVector<char, 0> objBuf;
  llvm::raw_svector_ostream objStream(objBuf);
  llvm::legacy::PassManager pm;
  if (tm->addPassesToEmitFile(pm, objStream, nullptr, llvm::CodeGenFileType::ObjectFile)) {
    errorOut = "[aot-shim-obj] TargetMachine cannot emit ObjectFile for " + normTriple;
    return false;
  }
  pm.run(mod);
  outObjBytes.assign(reinterpret_cast<const uint8_t *>(objBuf.data()),
                     reinterpret_cast<const uint8_t *>(objBuf.data()) + objBuf.size());
  return true;
}

void emitMetadataExports(llvm::LLVMContext &ctx, llvm::Module &mod, bool isWin64,
                         const HirProgram &prog) {
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto emitStrGetter = [&](llvm::StringRef fnName, llvm::StringRef val) {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {}, false),
                                      llvm::Function::ExternalLinkage, fnName, &mod);
    markExported(fn, isWin64);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
    b.CreateRet(b.CreateGlobalString(val));
  };
  emitStrGetter("tsfg_aot_abi_hash", prog.abiHash);
  emitStrGetter("tsfg_aot_static_schema_hash", prog.staticSchemaHash);

  auto *cntFn = llvm::Function::Create(llvm::FunctionType::get(i32Ty, {}, false),
                                       llvm::Function::ExternalLinkage, "tsfg_aot_module_global_count", &mod);
  markExported(cntFn, isWin64);
  llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", cntFn));
  b.CreateRet(llvm::ConstantInt::get(i32Ty, static_cast<uint32_t>(computeTotalGlobals(prog))));
}

} // namespace

bool emitNativeHotHostShimObj(const HirProgram &prog, const AotEntryEmitOptions &opts,
                              std::vector<uint8_t> &outObjBytes, std::string &errorOut) {
  const uint64_t totalGlobals = computeTotalGlobals(prog);
  if (totalGlobals > 65535ULL) {
    errorOut = "[aot-shim-globals] module global slot count " + std::to_string(totalGlobals) +
               " exceeds 16-bit limit (65535)";
    return false;
  }
  llvm::LLVMContext ctx;
  llvm::Module mod("tsfg-hot-host-shim", ctx);
  const std::string normTriple = normalizeAotTargetTriple(opts.targetTriple);
  const bool isWasm32 = aot::isWasm32Triple(normTriple);
  const bool isMachO = aot::isMachOTriple(normTriple);
  llvm::Triple triple(normTriple);
  const bool isWin64 = !isWasm32 && triple.isOSWindows();
  const bool useSret = isWin64 || isWasm32;
  const uint32_t ptrBytes = isWasm32 ? 4u : 8u;
  const llvm::Align ptrAlign(ptrBytes);
  const uint32_t hostApiStructSize = 8u + kHostApiFnCount * ptrBytes;

  auto *voidTy = llvm::Type::getVoidTy(ctx);
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *usizeTy = isWasm32 ? i32Ty : i64Ty;
  auto *f32Ty = llvm::Type::getFloatTy(ctx);
  auto *f64Ty = llvm::Type::getDoubleTy(ctx);
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *tsfgValTy = llvm::StructType::create(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, "TsfgVal");
  auto *sysvPairTy = llvm::StructType::get(ctx, {i64Ty, i64Ty}, false);
  auto sretAttr = llvm::Attribute::getWithStructRetType(ctx, tsfgValTy);
  auto byvalAttr = llvm::Attribute::getWithByValType(ctx, tsfgValTy);
  auto align8Attr = llvm::Attribute::getWithAlignment(ctx, llvm::Align(8));

  auto cI32 = [&](int64_t v) { return llvm::ConstantInt::get(i32Ty, static_cast<uint64_t>(v)); };
  auto cI64 = [&](uint64_t v) { return llvm::ConstantInt::get(i64Ty, v); };
  auto cUsize = [&](uint64_t v) { return llvm::ConstantInt::get(usizeTy, v); };
  auto cNull = [&]() { return llvm::ConstantPointerNull::get(ptrTy); };

  // Globals: g_host_api, g_global_base_offset, g_cell_map_static[8192], g_cell_map_ptr, g_cell_map_len
  auto *gHostApi = new llvm::GlobalVariable(mod, ptrTy, false, llvm::GlobalValue::InternalLinkage,
                                            cNull(), "g_host_api");
  gHostApi->setAlignment(ptrAlign);
  auto *gGlobalBaseOffset = new llvm::GlobalVariable(mod, i32Ty, false, llvm::GlobalValue::InternalLinkage,
                                                     cI32(0), "g_global_base_offset");
  auto *mapArrTy = llvm::ArrayType::get(i32Ty, 8192);
  auto *gMapStatic = new llvm::GlobalVariable(mod, mapArrTy, false, llvm::GlobalValue::InternalLinkage,
                                              llvm::ConstantAggregateZero::get(mapArrTy), "g_cell_map_static");
  gMapStatic->setAlignment(llvm::Align(4));
  auto *gMapPtr = new llvm::GlobalVariable(mod, ptrTy, false, llvm::GlobalValue::InternalLinkage,
                                           gMapStatic, "g_cell_map_ptr");
  gMapPtr->setAlignment(ptrAlign);
  auto *gMapLen = new llvm::GlobalVariable(mod, i32Ty, false, llvm::GlobalValue::InternalLinkage,
                                           cI32(0), "g_cell_map_len");
  auto *detMathArrTy = llvm::ArrayType::get(ptrTy, 13);
  auto *gDetMathFns = new llvm::GlobalVariable(mod, detMathArrTy, false, llvm::GlobalValue::InternalLinkage,
                                               llvm::ConstantAggregateZero::get(detMathArrTy), "g_det_math_fns");
  gDetMathFns->setAlignment(ptrAlign);

  llvm::Function *fnMalloc = nullptr;
  llvm::Function *fnFree = nullptr;
  if (!isWasm32) {
    fnMalloc = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {usizeTy}, false),
                                      llvm::Function::ExternalLinkage, "malloc", &mod);
    fnFree = llvm::Function::Create(llvm::FunctionType::get(voidTy, {ptrTy}, false),
                                    llvm::Function::ExternalLinkage, "free", &mod);
  }
  auto *fnModGetFn = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {i32Ty}, false),
                                            llvm::Function::ExternalLinkage, "tsfg_hot_module_get_fn", &mod);

  emitMetadataExports(ctx, mod, isWin64, prog);

  // tsfg_hot_bind_global_base(uint32_t base_offset) -> void
  // Isolates per-module global slots `(block_idx << 16) | local_slot` across multiple hot-dll/hot-so modules
  // and shares one ModuleGlobalBlock with companion VM bytecode.
  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(voidTy, {i32Ty}, false),
                                      llvm::Function::ExternalLinkage, "tsfg_hot_bind_global_base", &mod);
    markExported(fn, isWin64);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
    b.CreateStore(fn->getArg(0), gGlobalBaseOffset);
    b.CreateRetVoid();
  }

  // tsfg_hot_bind_det_math(const void *const *fns) -> void
  // Binds the 13 pure-software deterministic math C-ABI pointers in canonical index order:
  // 0:sqrt, 1:sin, 2:cos, 3:tan, 4:asin, 5:acos, 6:atan, 7:atan2, 8:exp, 9:log, 10:pow, 11:cbrt, 12:hypot.
  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(voidTy, {ptrTy}, false),
                                      llvm::Function::ExternalLinkage, "tsfg_hot_bind_det_math", &mod);
    markExported(fn, isWin64);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    auto *copyB = llvm::BasicBlock::Create(ctx, "copy", fn);
    auto *zeroB = llvm::BasicBlock::Create(ctx, "zero", fn);
    llvm::IRBuilder<> b(entry);
    llvm::Value *fnsArg = fn->getArg(0);
    const uint64_t detMathBytes = 13ULL * static_cast<uint64_t>(ptrBytes);
    b.CreateCondBr(b.CreateICmpNE(fnsArg, cNull()), copyB, zeroB);
    b.SetInsertPoint(copyB);
    b.CreateMemCpy(gDetMathFns, llvm::MaybeAlign(ptrBytes), fnsArg, llvm::MaybeAlign(ptrBytes),
                   cUsize(detMathBytes));
    b.CreateRetVoid();
    b.SetInsertPoint(zeroB);
    b.CreateMemSet(gDetMathFns, llvm::ConstantInt::get(i8Ty, 0), cUsize(detMathBytes),
                   llvm::MaybeAlign(ptrBytes));
    b.CreateRetVoid();
  }

  // Optional embedded companion VM bytecode for `@interpreted` / `"vm"` `.tpkg` functions.
  if (!opts.companionBytecode.empty()) {
    auto *bcData = llvm::ConstantDataArray::get(
        ctx, llvm::ArrayRef<uint8_t>(opts.companionBytecode.data(), opts.companionBytecode.size()));
    auto *bcGv = new llvm::GlobalVariable(
        mod, bcData->getType(), /*isConstant=*/true, llvm::GlobalValue::InternalLinkage,
        bcData, "g_tsfg_companion_tbc");
    bcGv->setAlignment(llvm::Align(8));

    auto *ptrFn = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {}, false),
                                         llvm::Function::ExternalLinkage, "tsfg_hot_companion_bytecode_ptr", &mod);
    markExported(ptrFn, isWin64);
    {
      llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", ptrFn));
      b.CreateRet(bcGv);
    }

    auto *lenFn = llvm::Function::Create(llvm::FunctionType::get(i32Ty, {}, false),
                                         llvm::Function::ExternalLinkage, "tsfg_hot_companion_bytecode_len", &mod);
    markExported(lenFn, isWin64);
    {
      llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", lenFn));
      b.CreateRet(cI32(static_cast<int64_t>(opts.companionBytecode.size())));
    }
  }

  // tsfg_hot_bind_host_api(const TsfgHostApi *api) -> int32_t
  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(i32Ty, {ptrTy}, false),
                                      llvm::Function::ExternalLinkage, "tsfg_hot_bind_host_api", &mod);
    markExported(fn, isWin64);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    auto *chkB = llvm::BasicBlock::Create(ctx, "chk", fn);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", fn);
    auto *badB = llvm::BasicBlock::Create(ctx, "bad", fn);
    llvm::IRBuilder<> b(entry);
    llvm::Value *api = fn->getArg(0);
    b.CreateCondBr(b.CreateICmpEQ(api, cNull()), badB, chkB);
    b.SetInsertPoint(chkB);
    llvm::Value *ver = b.CreateLoad(i32Ty, api);
    llvm::Value *sz = b.CreateLoad(i32Ty, b.CreateGEP(i8Ty, api, cUsize(4)));
    llvm::Value *valid =
        b.CreateAnd(b.CreateICmpEQ(ver, cI32(1)), b.CreateICmpUGE(sz, cI32(hostApiStructSize)));
    b.CreateCondBr(valid, okB, badB);
    b.SetInsertPoint(okB);
    b.CreateAlignedStore(api, gHostApi, ptrAlign);
    b.CreateRet(cI32(0));
    b.SetInsertPoint(badB);
    b.CreateRet(cI32(-1));
  }

  // tsfg_hot_bind_cell_map(const uint32_t *map, uint32_t count)
  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(voidTy, {ptrTy, i32Ty}, false),
                                      llvm::Function::ExternalLinkage, "tsfg_hot_bind_cell_map", &mod);
    markExported(fn, isWin64);
    if (isWasm32) {
      // Freestanding wasm32: use the static 8192-slot cell map table with LLVM bulk-memory
      // `memory.copy` intrinsic (zero libc `malloc`/`free`/`memcpy` imports, zero unload leak).
      auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
      auto *clearDone = llvm::BasicBlock::Create(ctx, "clear_done", fn);
      auto *useStatic = llvm::BasicBlock::Create(ctx, "use_static", fn);
      llvm::IRBuilder<> b(entry);
      llvm::Value *mapArg = fn->getArg(0);
      llvm::Value *cntArg = fn->getArg(1);
      b.CreateStore(cI32(0), gMapLen);
      llvm::Value *skip = b.CreateOr(
          b.CreateOr(b.CreateICmpEQ(mapArg, cNull()), b.CreateICmpEQ(cntArg, cI32(0))),
          b.CreateICmpUGT(cntArg, cI32(8192)));
      b.CreateCondBr(skip, clearDone, useStatic);
      b.SetInsertPoint(clearDone);
      b.CreateRetVoid();
      b.SetInsertPoint(useStatic);
      llvm::Value *bytes = b.CreateMul(cntArg, cUsize(4));
      b.CreateMemCpy(gMapStatic, llvm::MaybeAlign(4), mapArg, llvm::MaybeAlign(4), bytes);
      b.CreateAlignedStore(gMapStatic, gMapPtr, ptrAlign);
      b.CreateStore(cntArg, gMapLen);
      b.CreateRetVoid();
    } else {
      auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
      auto *freeOld = llvm::BasicBlock::Create(ctx, "free_old", fn);
      auto *afterFree = llvm::BasicBlock::Create(ctx, "after_free", fn);
      auto *clearDone = llvm::BasicBlock::Create(ctx, "clear_done", fn);
      auto *useStatic = llvm::BasicBlock::Create(ctx, "use_static", fn);
      auto *useHeap = llvm::BasicBlock::Create(ctx, "use_heap", fn);
      auto *heapOk = llvm::BasicBlock::Create(ctx, "heap_ok", fn);
      auto *heapFail = llvm::BasicBlock::Create(ctx, "heap_fail", fn);
      llvm::IRBuilder<> b(entry);
      llvm::Value *mapArg = fn->getArg(0);
      llvm::Value *cntArg = fn->getArg(1);
      llvm::Value *curPtr = b.CreateAlignedLoad(ptrTy, gMapPtr, ptrAlign);
      b.CreateCondBr(b.CreateICmpNE(curPtr, gMapStatic), freeOld, afterFree);
      b.SetInsertPoint(freeOld);
      b.CreateCall(fnFree, {curPtr});
      b.CreateAlignedStore(gMapStatic, gMapPtr, ptrAlign);
      b.CreateBr(afterFree);
      b.SetInsertPoint(afterFree);
      b.CreateStore(cI32(0), gMapLen);
      llvm::Value *isEmpty = b.CreateOr(b.CreateICmpEQ(mapArg, cNull()), b.CreateICmpEQ(cntArg, cI32(0)));
      auto *nonEmpty = llvm::BasicBlock::Create(ctx, "non_empty", fn);
      b.CreateCondBr(isEmpty, clearDone, nonEmpty);
      b.SetInsertPoint(clearDone);
      b.CreateRetVoid();
      b.SetInsertPoint(nonEmpty);
      llvm::Value *bytes = b.CreateMul(b.CreateZExt(cntArg, usizeTy), cUsize(4));
      b.CreateCondBr(b.CreateICmpULE(cntArg, cI32(8192)), useStatic, useHeap);
      b.SetInsertPoint(useStatic);
      b.CreateMemCpy(gMapStatic, llvm::MaybeAlign(4), mapArg, llvm::MaybeAlign(4), bytes);
      b.CreateAlignedStore(gMapStatic, gMapPtr, ptrAlign);
      b.CreateStore(cntArg, gMapLen);
      b.CreateRetVoid();
      b.SetInsertPoint(useHeap);
      llvm::Value *buf = b.CreateCall(fnMalloc, {bytes});
      b.CreateCondBr(b.CreateICmpNE(buf, cNull()), heapOk, heapFail);
      b.SetInsertPoint(heapOk);
      b.CreateMemCpy(buf, llvm::MaybeAlign(4), mapArg, llvm::MaybeAlign(4), bytes);
      b.CreateAlignedStore(buf, gMapPtr, ptrAlign);
      b.CreateStore(cntArg, gMapLen);
      b.CreateRetVoid();
      b.SetInsertPoint(heapFail);
      b.CreateRetVoid();
    }
  }

  // Exported hot wrappers: tsfg_hot_export_<safeSym> -> tsfg_hot_<safeSym>
  // Plus exported `tsfg_hot_module_desc` metadata table (`TsfgHotModuleDesc`, 32B x64 / 24B wasm32).
  auto *hotFnTy = llvm::FunctionType::get(i32Ty, {ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, false);
  auto *exportEntryTy = llvm::StructType::create(ctx, {ptrTy, ptrTy}, "TsfgHotExportEntry");
  auto *moduleDescTy =
      llvm::StructType::create(ctx, {i32Ty, i32Ty, i32Ty, i32Ty, ptrTy, ptrTy}, "TsfgHotModuleDesc");

  std::vector<llvm::Constant *> descExportEntries;
  const auto shimExports = collectShimExports(prog, opts.emitOnlyFnIds);
  descExportEntries.reserve(shimExports.size());
  for (size_t ei = 0; ei < shimExports.size(); ++ei) {
    const auto &ex = shimExports[ei];
    auto *targetFn = llvm::Function::Create(hotFnTy, llvm::Function::ExternalLinkage, ex.hotSym, &mod);
    auto *wrap = llvm::Function::Create(hotFnTy, llvm::Function::ExternalLinkage,
                                        "tsfg_hot_export_" + ex.safeSym, &mod);
    markExported(wrap, isWin64);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", wrap));
    auto *rv = b.CreateCall(targetFn, {wrap->getArg(0), wrap->getArg(1), wrap->getArg(2),
                                       wrap->getArg(3), wrap->getArg(4)});
    rv->setTailCall(true);
    b.CreateRet(rv);

    auto *nameData = llvm::ConstantDataArray::getString(ctx, ex.name, /*AddNull=*/true);
    auto *nameGv = new llvm::GlobalVariable(
        mod, nameData->getType(), /*isConstant=*/true, llvm::GlobalValue::PrivateLinkage,
        nameData, ".tsfg_exp_name_" + std::to_string(ei));
    nameGv->setUnnamedAddr(llvm::GlobalValue::UnnamedAddr::Global);
    descExportEntries.push_back(llvm::ConstantStruct::get(exportEntryTy, {nameGv, wrap}));
  }

  std::set<std::string> emitFilter(opts.emitOnlyFnIds.begin(), opts.emitOnlyFnIds.end());
  std::vector<llvm::Constant *> descInitFns;
  for (const auto &initId : prog.initOrder) {
    auto fit = prog.fnIndexById.find(initId);
    if (fit == prog.fnIndexById.end()) continue;
    const auto &hf = prog.functions[fit->second];
    if (hf.kind == "gpu_kernel" || hf.body.empty()) continue;
    if (!emitFilter.empty() && !emitFilter.count(hf.id) && !emitFilter.count(hf.name) &&
        !emitFilter.count(std::to_string(fit->second))) {
      continue;
    }
    std::string initSym = "tsfg_hot_fn_" + std::to_string(fit->second);
    llvm::Function *initFn = mod.getFunction(initSym);
    if (!initFn) {
      initFn = llvm::Function::Create(hotFnTy, llvm::Function::ExternalLinkage, initSym, &mod);
    }
    descInitFns.push_back(initFn);
  }

  llvm::Constant *exportsTablePtr = cNull();
  if (!descExportEntries.empty()) {
    auto *expArrTy = llvm::ArrayType::get(exportEntryTy, descExportEntries.size());
    auto *expArrGv = new llvm::GlobalVariable(
        mod, expArrTy, /*isConstant=*/true, llvm::GlobalValue::InternalLinkage,
        llvm::ConstantArray::get(expArrTy, descExportEntries), "g_tsfg_hot_exports");
    expArrGv->setAlignment(ptrAlign);
    exportsTablePtr = expArrGv;
  }

  llvm::Constant *initsTablePtr = cNull();
  if (!descInitFns.empty()) {
    auto *initArrTy = llvm::ArrayType::get(ptrTy, descInitFns.size());
    auto *initArrGv = new llvm::GlobalVariable(
        mod, initArrTy, /*isConstant=*/true, llvm::GlobalValue::InternalLinkage,
        llvm::ConstantArray::get(initArrTy, descInitFns), "g_tsfg_hot_inits");
    initArrGv->setAlignment(ptrAlign);
    initsTablePtr = initArrGv;
  }

  auto *descInit = llvm::ConstantStruct::get(
      moduleDescTy,
      {cI32(kHotModuleDescMagic), cI32(kHotModuleDescVersion),
       cI32(static_cast<int64_t>(descExportEntries.size())),
       cI32(static_cast<int64_t>(descInitFns.size())), exportsTablePtr, initsTablePtr});
  auto *descGv = new llvm::GlobalVariable(
      mod, moduleDescTy, /*isConstant=*/true, llvm::GlobalValue::ExternalLinkage,
      descInit, "tsfg_hot_module_desc");
  descGv->setAlignment(ptrAlign);
  markExported(descGv, isWin64);

  // Helper: load function pointer at slot `slotIdx` (0..100) from g_host_api.
  auto loadHostFn = [&](llvm::IRBuilder<> &b, llvm::Value *api, uint32_t slotIdx) -> llvm::Value * {
    llvm::Value *slotPtr = b.CreateGEP(
        i8Ty, api, cUsize(8ULL + static_cast<uint64_t>(slotIdx) * static_cast<uint64_t>(ptrBytes)));
    return b.CreateAlignedLoad(ptrTy, slotPtr, ptrAlign);
  };

  auto emitForward = [&](llvm::StringRef symName, uint32_t slotIdx, llvm::Type *retTy,
                         llvm::ArrayRef<llvm::Type *> paramTys, bool sret0 = false,
                         int64_t nullRetInt = 0,
                         llvm::ArrayRef<unsigned> wasmByvalIndices = {},
                         llvm::ArrayRef<unsigned> darwinZextIndices = {}) {
    auto *ft = llvm::FunctionType::get(retTy, paramTys, false);
    auto *fn = llvm::Function::Create(ft, llvm::Function::ExternalLinkage, symName, &mod);
    if (sret0 && useSret) {
      fn->addParamAttr(0, sretAttr);
      fn->addParamAttr(0, align8Attr);
    }
    if (isWasm32) {
      for (unsigned idx : wasmByvalIndices) {
        fn->addParamAttr(idx, byvalAttr);
        fn->addParamAttr(idx, align8Attr);
      }
    }
    if (isMachO) {
      for (unsigned idx : darwinZextIndices) {
        fn->addParamAttr(idx, llvm::Attribute::ZExt);
      }
    }
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", fn);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", fn);
    llvm::IRBuilder<> b(entry);
    llvm::Value *api = b.CreateAlignedLoad(ptrTy, gHostApi, ptrAlign);
    b.CreateCondBr(b.CreateICmpNE(api, cNull()), okB, nullB);
    b.SetInsertPoint(okB);
    llvm::Value *fp = loadHostFn(b, api, slotIdx);
    llvm::SmallVector<llvm::Value *, 8> args;
    for (auto &a : fn->args()) args.push_back(&a);
    auto *call = b.CreateCall(ft, fp, args);
    if (sret0 && useSret) {
      call->addParamAttr(0, sretAttr);
      call->addParamAttr(0, align8Attr);
    }
    if (isWasm32) {
      for (unsigned idx : wasmByvalIndices) {
        call->addParamAttr(idx, byvalAttr);
        call->addParamAttr(idx, align8Attr);
      }
    }
    if (isMachO) {
      for (unsigned idx : darwinZextIndices) {
        call->addParamAttr(idx, llvm::Attribute::ZExt);
      }
    }
    if (retTy->isVoidTy()) b.CreateRetVoid();
    else b.CreateRet(call);
    b.SetInsertPoint(nullB);
    if (retTy->isVoidTy()) {
      if (sret0 && useSret) {
        b.CreateMemSet(fn->getArg(0), llvm::ConstantInt::get(i8Ty, 0), cUsize(16), llvm::MaybeAlign(8));
      }
      b.CreateRetVoid();
    } else if (nullRetInt != 0 && retTy->isIntegerTy()) {
      b.CreateRet(llvm::ConstantInt::get(retTy, static_cast<uint64_t>(nullRetInt)));
    } else {
      b.CreateRet(llvm::Constant::getNullValue(retTy));
    }
  };

  // Standard forwarding thunks matching TsfgHostApi slots 0..100!
  emitForward("tsfg_rt_reset_call", 0, voidTy, {ptrTy, i64Ty, i32Ty});
  emitForward("tsfg_rt_get_fuel", 1, i64Ty, {ptrTy});
  emitForward("tsfg_rt_fuel_step", 2, i32Ty, {ptrTy, i32Ty});
  emitForward("tsfg_rt_set_trap", 3, voidTy, {ptrTy, i32Ty});
  emitForward("tsfg_rt_get_trap", 4, i32Ty, {ptrTy});
  emitForward("tsfg_rt_has_exc", 6, i32Ty, {ptrTy});
  emitForward("tsfg_rt_push_shadow_frame", 8, voidTy, {ptrTy, ptrTy});
  emitForward("tsfg_rt_pop_shadow_frame", 9, voidTy, {ptrTy, ptrTy});
  emitForward("tsfg_rt_gc_safepoint", 10, voidTy, {ptrTy});
  emitForward("tsfg_rt_alloc_obj", 11, ptrTy, {ptrTy, i64Ty, i32Ty, i32Ty});
  emitForward("tsfg_rt_obj_type_id", 12, i64Ty, {ptrTy});
  emitForward("tsfg_rt_obj_get_scalar", 13, i64Ty, {ptrTy, i32Ty});
  emitForward("tsfg_rt_obj_set_scalar", 14, voidTy, {ptrTy, i32Ty, i64Ty});
  emitForward("tsfg_rt_obj_get_ref", 15, ptrTy, {ptrTy, i32Ty});
  emitForward("tsfg_rt_obj_set_ref", 16, voidTy, {ptrTy, ptrTy, i32Ty, ptrTy});
  emitForward("tsfg_rt_alloc_array", 17, ptrTy, {ptrTy, i32Ty});
  emitForward("tsfg_rt_array_len", 18, i32Ty, {ptrTy});
  emitForward("tsfg_rt_array_resize", 23, voidTy, {ptrTy, ptrTy, i32Ty});
  emitForward("tsfg_rt_alloc_span", 24, ptrTy, {ptrTy, ptrTy, i32Ty, i32Ty, i32Ty});
  emitForward("tsfg_rt_span_release", 25, voidTy, {ptrTy, ptrTy});
  emitForward("tsfg_rt_span_len", 26, i32Ty, {ptrTy, ptrTy});
  emitForward("tsfg_rt_alloc_string_u16", 29, ptrTy, {ptrTy, ptrTy, i32Ty});
  emitForward("tsfg_rt_string_len", 30, i32Ty, {ptrTy});
  emitForward("tsfg_rt_string_char_code_at", 31, i32Ty, {ptrTy, ptrTy, i32Ty});
  emitForward("tsfg_rt_string_concat", 32, ptrTy, {ptrTy, ptrTy, ptrTy});
  emitForward("tsfg_rt_string_slice", 33, ptrTy, {ptrTy, ptrTy, i32Ty, i32Ty});
  emitForward("tsfg_rt_string_to_strict_view", 34, i32Ty, {ptrTy, ptrTy, ptrTy});
  emitForward("tsfg_rt_val_to_string_parts", 35, ptrTy, {ptrTy, i16Ty, i64Ty}, false, 0, {}, {1u});
  emitForward("tsfg_rt_alloc_env", 36, ptrTy, {ptrTy, i32Ty, ptrTy});
  emitForward("tsfg_rt_alloc_map", 38, ptrTy, {ptrTy});
  emitForward("tsfg_rt_map_size", 43, i32Ty, {ptrTy});
  emitForward("tsfg_rt_alloc_set", 44, ptrTy, {ptrTy});
  emitForward("tsfg_rt_set_size", 48, i32Ty, {ptrTy});
  emitForward("tsfg_rt_div_i32", 51, i32Ty, {ptrTy, i32Ty, i32Ty});
  emitForward("tsfg_rt_rem_i32", 52, i32Ty, {ptrTy, i32Ty, i32Ty});
  emitForward("tsfg_rt_div_i64", 53, i64Ty, {ptrTy, i64Ty, i64Ty});
  emitForward("tsfg_rt_rem_i64", 54, i64Ty, {ptrTy, i64Ty, i64Ty});
  emitForward("tsfg_rt_shift_check", 55, i32Ty, {ptrTy, i64Ty, i32Ty});
  emitForward("tsfg_rt_register_hot_native", 56, i32Ty, {ptrTy, i32Ty, ptrTy});
  emitForward("tsfg_rt_map_clear", 59, voidTy, {ptrTy, ptrTy});
  emitForward("tsfg_rt_set_clear", 60, voidTy, {ptrTy, ptrTy});
  emitForward("tsfg_rt_enter_nested_budget", 61, i32Ty, {ptrTy, i64Ty, i32Ty});
  emitForward("tsfg_rt_leave_nested_budget", 62, voidTy, {ptrTy, i32Ty});
  emitForward("tsfg_rt_string_to_case", 64, ptrTy, {ptrTy, ptrTy, i32Ty});
  emitForward("tsfg_rt_console_write", 65, voidTy, {ptrTy, ptrTy, i32Ty});
  emitForward("tsfg_rt_string_view_byte_len", 66, i32Ty, {ptrTy, ptrTy});
  emitForward("tsfg_rt_string_view_byte_at", 67, i32Ty, {ptrTy, ptrTy, i32Ty});
  emitForward("tsfg_rt_string_to_lossy_view", 68, ptrTy, {ptrTy, ptrTy});
  emitForward("tsfg_rt_map_entries", 69, ptrTy, {ptrTy, ptrTy});
  emitForward("tsfg_rt_set_values", 70, ptrTy, {ptrTy, ptrTy});
  emitForward("tsfg_rt_round_f16", 71, f32Ty, {f64Ty});
  emitForward("tsfg_rt_f16_to_u16_bits", 72, i32Ty, {f32Ty});
  emitForward("tsfg_rt_u16_bits_to_f16", 73, f32Ty, {i32Ty});
  emitForward("tsfg_rt_arena_reset", 76, voidTy, {ptrTy});
  emitForward("tsfg_rt_arena_used_bytes", 77, usizeTy, {ptrTy});
  emitForward("tsfg_rt_arena_peak_bytes", 78, usizeTy, {ptrTy});
  emitForward("tsfg_rt_span_is_mutable", 82, i32Ty, {ptrTy, ptrTy});
  emitForward("tsfg_rt_scratch_mark_gen", 85, i64Ty, {ptrTy});
  emitForward("tsfg_rt_scratch_rewind_gen", 86, i32Ty, {ptrTy, i64Ty});
  emitForward("tsfg_rt_scratch_alloc_span_h", 87, i64Ty, {ptrTy, i32Ty, i32Ty, i32Ty});
  emitForward("tsfg_rt_scratch_alloc_read_span_h", 88, i64Ty, {ptrTy, i32Ty, ptrTy});
  emitForward("tsfg_rt_scratch_span_len_h", 89, i32Ty, {ptrTy, i64Ty});
  emitForward("tsfg_rt_scratch_span_get_h", 90, voidTy, {ptrTy, i64Ty, i32Ty, ptrTy});
  emitForward("tsfg_rt_scratch_span_set_h", 91, voidTy, {ptrTy, i64Ty, i32Ty, ptrTy});
  emitForward("tsfg_rt_vec_op", 92, voidTy, {ptrTy, i32Ty, ptrTy, i32Ty, ptrTy});
  emitForward("tsfg_rt_vec_field_get", 93, voidTy, {ptrTy, i32Ty, i32Ty, ptrTy, ptrTy});
  emitForward("tsfg_rt_byte_view_new", 94, voidTy, {ptrTy, ptrTy, i32Ty, ptrTy});
  emitForward("tsfg_rt_byte_view_release", 95, voidTy, {ptrTy, ptrTy});
  emitForward("tsfg_rt_byte_op", 96, voidTy, {ptrTy, i32Ty, ptrTy, ptrTy, ptrTy});
  emitForward("tsfg_rt_call_host_fn", 97, i32Ty, {ptrTy, ptrTy, usizeTy, ptrTy, i32Ty, ptrTy}, false, 13);
  emitForward("tsfg_rt_scratch_write_op", 98, i32Ty, {ptrTy, i32Ty, i64Ty, i32Ty, ptrTy});
  emitForward("tsfg_rt_record_aot_frame", 99, voidTy, {ptrTy, ptrTy, i32Ty, i32Ty, ptrTy});
  emitForward("tsfg_rt_alloc_byte_array", 100, ptrTy, {ptrTy, i32Ty});
  emitForward("tsfg_rt_alloc_packed_array", 101, ptrTy, {ptrTy, i32Ty, i32Ty});

  // Pure-software deterministic math forwarding thunks (bound via `tsfg_hot_bind_det_math`).
  auto emitDetMathForward = [&](llvm::StringRef symName, uint32_t idx, bool binary) {
    llvm::SmallVector<llvm::Type *, 2> ps;
    ps.push_back(f64Ty);
    if (binary) ps.push_back(f64Ty);
    auto *ft = llvm::FunctionType::get(f64Ty, ps, false);
    auto *fn = llvm::Function::Create(ft, llvm::Function::ExternalLinkage, symName, &mod);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", fn);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", fn);
    llvm::IRBuilder<> b(entry);
    llvm::Value *slotPtr = b.CreateInBoundsGEP(detMathArrTy, gDetMathFns, {cUsize(0), cUsize(idx)});
    llvm::Value *fp = b.CreateAlignedLoad(ptrTy, slotPtr, ptrAlign);
    b.CreateCondBr(b.CreateICmpNE(fp, cNull()), okB, nullB);
    b.SetInsertPoint(okB);
    llvm::SmallVector<llvm::Value *, 2> args;
    for (auto &a : fn->args()) args.push_back(&a);
    auto *call = b.CreateCall(ft, fp, args);
    call->setTailCall(true);
    b.CreateRet(call);
    b.SetInsertPoint(nullB);
    b.CreateRet(b.CreateBitCast(cI64(0x7ff8000000000000ULL), f64Ty));
  };
  emitDetMathForward("tsfg_rt_det_sqrt_f64", 0, false);
  emitDetMathForward("tsfg_rt_det_sin_f64", 1, false);
  emitDetMathForward("tsfg_rt_det_cos_f64", 2, false);
  emitDetMathForward("tsfg_rt_det_tan_f64", 3, false);
  emitDetMathForward("tsfg_rt_det_asin_f64", 4, false);
  emitDetMathForward("tsfg_rt_det_acos_f64", 5, false);
  emitDetMathForward("tsfg_rt_det_atan_f64", 6, false);
  emitDetMathForward("tsfg_rt_det_atan2_f64", 7, true);
  emitDetMathForward("tsfg_rt_det_exp_f64", 8, false);
  emitDetMathForward("tsfg_rt_det_log_f64", 9, false);
  emitDetMathForward("tsfg_rt_det_pow_f64", 10, true);
  emitDetMathForward("tsfg_rt_det_cbrt_f64", 11, false);
  emitDetMathForward("tsfg_rt_det_hypot_f64", 12, true);

  if (isWasm32) {
    // On freestanding wasm32 `dylink.0` side modules, forward `tsfg_rt_det_fmod_f64`/`f32`
    // to the main runtime's exported symbols via explicit `env` Wasm imports when the program
    // uses float remainder (`%`/`%=`), so `wasm-ld -shared` links cleanly without `--allow-undefined`.
    auto isFloatLike = [](llvm::StringRef ty) {
      return ty == "f64" || ty == "number" || ty == "f32" || ty == "f16" || ty.empty() ||
             ty == "any" || ty.find('|') != llvm::StringRef::npos;
    };
    auto exprHasFloatRem = [&](auto &&self, const HirExpr *e) -> bool {
      if (!e) return false;
      if ((e->op == "%" || e->op == "%=") &&
          (isFloatLike(e->type) || (e->left && isFloatLike(e->left->type)) ||
           (e->right && isFloatLike(e->right->type)))) {
        return true;
      }
      if (self(self, e->left.get()) || self(self, e->right.get()) || self(self, e->cond.get()) ||
          self(self, e->thenExpr.get()) || self(self, e->elseExpr.get()) || self(self, e->receiver.get())) {
        return true;
      }
      for (const auto &a : e->args) {
        if (self(self, a.get())) return true;
      }
      for (const auto &p : e->props) {
        if (self(self, p.value.get())) return true;
      }
      return false;
    };
    auto stmtHasFloatRem = [&](auto &&self, const HirStmt &s) -> bool {
      if (exprHasFloatRem(exprHasFloatRem, s.expr.get()) ||
          exprHasFloatRem(exprHasFloatRem, s.cond.get()) ||
          exprHasFloatRem(exprHasFloatRem, s.update.get())) {
        return true;
      }
      if (s.init && self(self, *s.init)) return true;
      for (const auto &st : s.thenStmts) if (self(self, st)) return true;
      for (const auto &st : s.elseStmts) if (self(self, st)) return true;
      for (const auto &st : s.body) if (self(self, st)) return true;
      for (const auto &st : s.catchBody) if (self(self, st)) return true;
      for (const auto &st : s.finallyBody) if (self(self, st)) return true;
      for (const auto &c : s.cases) {
        if (exprHasFloatRem(exprHasFloatRem, c.test.get())) return true;
        for (const auto &st : c.body) if (self(self, st)) return true;
      }
      return false;
    };
    bool needsWasmFmod = false;
    for (const auto &hf : prog.functions) {
      for (const auto &st : hf.body) {
        if (stmtHasFloatRem(stmtHasFloatRem, st)) {
          needsWasmFmod = true;
          break;
        }
      }
      if (needsWasmFmod) break;
    }
    if (needsWasmFmod) {
      auto emitWasmEnvImportForward = [&](llvm::StringRef symName, llvm::Type *ty) {
        auto *ft = llvm::FunctionType::get(ty, {ty, ty}, false);
        auto *impFn = llvm::Function::Create(ft, llvm::Function::ExternalLinkage,
                                             std::string("__tsfg_env_") + symName.str(), &mod);
        impFn->addFnAttr("wasm-import-module", "env");
        impFn->addFnAttr("wasm-import-name", symName);
        auto *fn = llvm::Function::Create(ft, llvm::Function::ExternalLinkage, symName, &mod);
        fn->setVisibility(llvm::GlobalValue::HiddenVisibility);
        llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
        auto *call = b.CreateCall(ft, impFn, {fn->getArg(0), fn->getArg(1)});
        b.CreateRet(call);
      };
      emitWasmEnvImportForward("tsfg_rt_det_fmod_f64", f64Ty);
      emitWasmEnvImportForward("tsfg_rt_det_fmod_f32", f32Ty);
    }
  }

  // ABI-sensitive TsfgVal by-value / sret forwarding thunks:
  auto emitGlobalOffsetForward = [&](llvm::StringRef symName, uint32_t slotIdx, llvm::Type *retTy,
                                     llvm::ArrayRef<llvm::Type *> paramTys, unsigned slotArgIdx,
                                     bool sret0 = false,
                                     llvm::ArrayRef<unsigned> wasmByvalIndices = {}) {
    auto *ft = llvm::FunctionType::get(retTy, paramTys, false);
    auto *fn = llvm::Function::Create(ft, llvm::Function::ExternalLinkage, symName, &mod);
    if (sret0 && useSret) {
      fn->addParamAttr(0, sretAttr);
      fn->addParamAttr(0, align8Attr);
    }
    if (isWasm32) {
      for (unsigned idx : wasmByvalIndices) {
        fn->addParamAttr(idx, byvalAttr);
        fn->addParamAttr(idx, align8Attr);
      }
    }
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", fn);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", fn);
    llvm::IRBuilder<> b(entry);
    llvm::Value *api = b.CreateAlignedLoad(ptrTy, gHostApi, ptrAlign);
    llvm::Value *slotOk = b.CreateICmpULT(fn->getArg(slotArgIdx), cI32(65536));
    llvm::Value *canRun = b.CreateAnd(b.CreateICmpNE(api, cNull()), slotOk);
    b.CreateCondBr(canRun, okB, nullB);
    b.SetInsertPoint(okB);
    llvm::Value *fp = loadHostFn(b, api, slotIdx);
    llvm::Value *baseOff = b.CreateLoad(i32Ty, gGlobalBaseOffset);
    llvm::SmallVector<llvm::Value *, 8> args;
    for (unsigned idx = 0; idx < fn->arg_size(); ++idx) {
      llvm::Value *av = fn->getArg(idx);
      if (idx == slotArgIdx) {
        av = b.CreateAdd(av, baseOff);
      }
      args.push_back(av);
    }
    auto *call = b.CreateCall(ft, fp, args);
    if (sret0 && useSret) {
      call->addParamAttr(0, sretAttr);
      call->addParamAttr(0, align8Attr);
    }
    if (isWasm32) {
      for (unsigned idx : wasmByvalIndices) {
        call->addParamAttr(idx, byvalAttr);
        call->addParamAttr(idx, align8Attr);
      }
    }
    if (retTy->isVoidTy()) b.CreateRetVoid();
    else b.CreateRet(call);
    b.SetInsertPoint(nullB);
    if (retTy->isVoidTy()) {
      if (sret0 && useSret) {
        b.CreateMemSet(fn->getArg(0), llvm::ConstantInt::get(i8Ty, 0), cUsize(16), llvm::MaybeAlign(8));
      }
      b.CreateRetVoid();
    } else {
      b.CreateRet(llvm::Constant::getNullValue(retTy));
    }
  };

  if (useSret) {
    emitForward("tsfg_rt_throw", 5, voidTy, {ptrTy, ptrTy}, false, 0, {1u});
    emitForward("tsfg_rt_take_exc", 7, voidTy, {ptrTy, ptrTy}, true);
    emitForward("tsfg_rt_array_get", 19, voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, true);
    emitForward("tsfg_rt_array_set", 20, voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false, 0, {3u});
    emitForward("tsfg_rt_array_push", 21, i32Ty, {ptrTy, ptrTy, ptrTy}, false, 0, {2u});
    emitForward("tsfg_rt_array_pop", 22, voidTy, {ptrTy, ptrTy, ptrTy}, true);
    emitForward("tsfg_rt_span_get", 27, voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, true);
    emitForward("tsfg_rt_span_set", 28, voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false, 0, {3u});
    emitForward("tsfg_rt_map_get", 39, voidTy, {ptrTy, ptrTy, ptrTy, ptrTy}, true, 0, {3u});
    emitForward("tsfg_rt_map_set", 40, voidTy, {ptrTy, ptrTy, ptrTy, ptrTy}, false, 0, {2u, 3u});
    emitForward("tsfg_rt_map_has", 41, i32Ty, {ptrTy, ptrTy, ptrTy}, false, 0, {2u});
    emitForward("tsfg_rt_map_delete", 42, i32Ty, {ptrTy, ptrTy, ptrTy}, false, 0, {2u});
    emitForward("tsfg_rt_set_add", 45, voidTy, {ptrTy, ptrTy, ptrTy}, false, 0, {2u});
    emitForward("tsfg_rt_set_has", 46, i32Ty, {ptrTy, ptrTy, ptrTy}, false, 0, {2u});
    emitForward("tsfg_rt_set_delete", 47, i32Ty, {ptrTy, ptrTy, ptrTy}, false, 0, {2u});
    emitGlobalOffsetForward("tsfg_rt_global_get", 49, voidTy, {ptrTy, ptrTy, i32Ty}, 2, true);
    emitGlobalOffsetForward("tsfg_rt_global_set", 50, voidTy, {ptrTy, i32Ty, ptrTy}, 1, false, {2u});
    emitForward("tsfg_rt_span_get_unchecked", 83, voidTy, {ptrTy, ptrTy, ptrTy, i32Ty}, true);
    emitForward("tsfg_rt_span_set_unchecked", 84, voidTy, {ptrTy, ptrTy, i32Ty, ptrTy}, false, 0, {3u});
  } else {
    emitForward("tsfg_rt_throw", 5, voidTy, {ptrTy, i64Ty, i64Ty});
    emitForward("tsfg_rt_take_exc", 7, sysvPairTy, {ptrTy});
    emitForward("tsfg_rt_array_get", 19, sysvPairTy, {ptrTy, ptrTy, i32Ty});
    emitForward("tsfg_rt_array_set", 20, voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
    emitForward("tsfg_rt_array_push", 21, i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
    emitForward("tsfg_rt_array_pop", 22, sysvPairTy, {ptrTy, ptrTy});
    emitForward("tsfg_rt_span_get", 27, sysvPairTy, {ptrTy, ptrTy, i32Ty});
    emitForward("tsfg_rt_span_set", 28, voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
    emitForward("tsfg_rt_map_get", 39, sysvPairTy, {ptrTy, ptrTy, i64Ty, i64Ty});
    emitForward("tsfg_rt_map_set", 40, voidTy, {ptrTy, ptrTy, i64Ty, i64Ty, i64Ty, i64Ty});
    emitForward("tsfg_rt_map_has", 41, i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
    emitForward("tsfg_rt_map_delete", 42, i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
    emitForward("tsfg_rt_set_add", 45, voidTy, {ptrTy, ptrTy, i64Ty, i64Ty});
    emitForward("tsfg_rt_set_has", 46, i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
    emitForward("tsfg_rt_set_delete", 47, i32Ty, {ptrTy, ptrTy, i64Ty, i64Ty});
    emitGlobalOffsetForward("tsfg_rt_global_get", 49, sysvPairTy, {ptrTy, i32Ty}, 1);
    emitGlobalOffsetForward("tsfg_rt_global_set", 50, voidTy, {ptrTy, i32Ty, i64Ty, i64Ty}, 1);
    emitForward("tsfg_rt_span_get_unchecked", 83, sysvPairTy, {ptrTy, ptrTy, i32Ty});
    emitForward("tsfg_rt_span_set_unchecked", 84, voidTy, {ptrTy, ptrTy, i32Ty, i64Ty, i64Ty});
  }

  // Special remapping thunks: tsfg_rt_alloc_closure (slot 37) and tsfg_rt_call_hot (slot 58).
  {
    auto *allocClTy = llvm::FunctionType::get(ptrTy, {ptrTy, i32Ty, ptrTy}, false);
    auto *regDynTy = llvm::FunctionType::get(i32Ty, {ptrTy, ptrTy}, false);
    auto *fn = llvm::Function::Create(allocClTy, llvm::Function::ExternalLinkage, "tsfg_rt_alloc_closure", &mod);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    auto *nullB = llvm::BasicBlock::Create(ctx, "null", fn);
    auto *chkMapB = llvm::BasicBlock::Create(ctx, "chk_map", fn);
    auto *loadMapB = llvm::BasicBlock::Create(ctx, "load_map", fn);
    auto *mappedB = llvm::BasicBlock::Create(ctx, "mapped", fn);
    auto *dynB = llvm::BasicBlock::Create(ctx, "dyn", fn);
    auto *dynOkB = llvm::BasicBlock::Create(ctx, "dyn_ok", fn);
    llvm::IRBuilder<> b(entry);
    llvm::Value *api = b.CreateAlignedLoad(ptrTy, gHostApi, ptrAlign);
    b.CreateCondBr(b.CreateICmpEQ(api, cNull()), nullB, chkMapB);
    b.SetInsertPoint(nullB);
    b.CreateRet(cNull());
    b.SetInsertPoint(chkMapB);
    llvm::Value *fnId = fn->getArg(1);
    llvm::Value *mlen = b.CreateLoad(i32Ty, gMapLen);
    b.CreateCondBr(b.CreateICmpULT(fnId, mlen), loadMapB, dynB);
    b.SetInsertPoint(loadMapB);
    llvm::Value *mptr = b.CreateAlignedLoad(ptrTy, gMapPtr, ptrAlign);
    llvm::Value *fnIdIdx = isWasm32 ? static_cast<llvm::Value *>(fnId) : b.CreateZExt(fnId, i64Ty);
    llvm::Value *mapped = b.CreateLoad(i32Ty, b.CreateGEP(i32Ty, mptr, fnIdIdx));
    b.CreateCondBr(b.CreateICmpNE(mapped, cI32(-1)), mappedB, dynB);
    b.SetInsertPoint(mappedB);
    b.CreateRet(b.CreateCall(allocClTy, loadHostFn(b, api, 37), {fn->getArg(0), mapped, fn->getArg(2)}));
    b.SetInsertPoint(dynB);
    llvm::Value *localFn = b.CreateCall(fnModGetFn, {fnId});
    auto *regB = llvm::BasicBlock::Create(ctx, "reg", fn);
    b.CreateCondBr(b.CreateICmpNE(localFn, cNull()), regB, nullB);
    b.SetInsertPoint(regB);
    llvm::Value *dynId = b.CreateCall(regDynTy, loadHostFn(b, api, 57), {fn->getArg(0), localFn});
    b.CreateCondBr(b.CreateICmpNE(dynId, cI32(-1)), dynOkB, nullB);
    b.SetInsertPoint(dynOkB);
    b.CreateRet(b.CreateCall(allocClTy, loadHostFn(b, api, 37), {fn->getArg(0), dynId, fn->getArg(2)}));
  }

  {
    auto *callHotTy = llvm::FunctionType::get(i32Ty, {ptrTy, i32Ty, ptrTy, ptrTy, i32Ty, ptrTy}, false);
    auto *callLocalTy = llvm::FunctionType::get(i32Ty, {ptrTy, ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, false);
    auto *setTrapTy = llvm::FunctionType::get(voidTy, {ptrTy, i32Ty}, false);
    auto *fn = llvm::Function::Create(callHotTy, llvm::Function::ExternalLinkage, "tsfg_rt_call_hot", &mod);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    auto *noApiB = llvm::BasicBlock::Create(ctx, "no_api", fn);
    auto *chkHiB = llvm::BasicBlock::Create(ctx, "chk_hi", fn);
    auto *hiB = llvm::BasicBlock::Create(ctx, "hi", fn);
    auto *chkMapB = llvm::BasicBlock::Create(ctx, "chk_map", fn);
    auto *loadMapB = llvm::BasicBlock::Create(ctx, "load_map", fn);
    auto *mappedB = llvm::BasicBlock::Create(ctx, "mapped", fn);
    auto *localB = llvm::BasicBlock::Create(ctx, "local", fn);
    auto *localOkB = llvm::BasicBlock::Create(ctx, "local_ok", fn);
    auto *trapB = llvm::BasicBlock::Create(ctx, "trap", fn);
    llvm::IRBuilder<> b(entry);
    llvm::Value *api = b.CreateAlignedLoad(ptrTy, gHostApi, ptrAlign);
    b.CreateCondBr(b.CreateICmpEQ(api, cNull()), noApiB, chkHiB);
    b.SetInsertPoint(noApiB);
    b.CreateRet(cI32(13));
    b.SetInsertPoint(chkHiB);
    llvm::Value *fnId = fn->getArg(1);
    llvm::Value *isHi = b.CreateICmpNE(b.CreateAnd(fnId, cI32(static_cast<int32_t>(0x80000000u))), cI32(0));
    b.CreateCondBr(isHi, hiB, chkMapB);
    b.SetInsertPoint(hiB);
    llvm::Value *hostId = b.CreateAnd(fnId, cI32(0x7FFFFFFF));
    b.CreateRet(b.CreateCall(callHotTy, loadHostFn(b, api, 58),
                             {fn->getArg(0), hostId, fn->getArg(2), fn->getArg(3), fn->getArg(4), fn->getArg(5)}));
    b.SetInsertPoint(chkMapB);
    llvm::Value *mlen = b.CreateLoad(i32Ty, gMapLen);
    b.CreateCondBr(b.CreateICmpULT(fnId, mlen), loadMapB, localB);
    b.SetInsertPoint(loadMapB);
    llvm::Value *mptr = b.CreateAlignedLoad(ptrTy, gMapPtr, ptrAlign);
    llvm::Value *fnIdIdx = isWasm32 ? static_cast<llvm::Value *>(fnId) : b.CreateZExt(fnId, i64Ty);
    llvm::Value *mapped = b.CreateLoad(i32Ty, b.CreateGEP(i32Ty, mptr, fnIdIdx));
    b.CreateCondBr(b.CreateICmpNE(mapped, cI32(-1)), mappedB, localB);
    b.SetInsertPoint(mappedB);
    b.CreateRet(b.CreateCall(callHotTy, loadHostFn(b, api, 58),
                             {fn->getArg(0), mapped, fn->getArg(2), fn->getArg(3), fn->getArg(4), fn->getArg(5)}));
    b.SetInsertPoint(localB);
    llvm::Value *localFn = b.CreateCall(fnModGetFn, {fnId});
    b.CreateCondBr(b.CreateICmpNE(localFn, cNull()), localOkB, trapB);
    b.SetInsertPoint(localOkB);
    b.CreateRet(b.CreateCall(callLocalTy, loadHostFn(b, api, 63),
                             {fn->getArg(0), localFn, fn->getArg(2), fn->getArg(3), fn->getArg(4), fn->getArg(5)}));
    b.SetInsertPoint(trapB);
    b.CreateCall(setTrapTy, loadHostFn(b, api, 3), {fn->getArg(0), cI32(13)});
    b.CreateRet(cI32(13));
  }

  return emitModuleToObjectBytes(mod, opts, outObjBytes, errorOut);
}

bool emitNativeSharedLibShimObj(const HirProgram &prog, const AotEntryEmitOptions &opts,
                                std::vector<uint8_t> &outObjBytes, std::string &errorOut) {
  const uint64_t totalGlobals = computeTotalGlobals(prog);
  if (totalGlobals > 65535ULL) {
    errorOut = "[aot-shim-globals] module global slot count " + std::to_string(totalGlobals) +
               " exceeds 16-bit limit (65535)";
    return false;
  }
  llvm::LLVMContext ctx;
  llvm::Module mod("tsfg-shared-lib-shim", ctx);
  const std::string normTriple = normalizeAotTargetTriple(opts.targetTriple);
  const bool isWasm32 = aot::isWasm32Triple(normTriple);
  llvm::Triple triple(normTriple);
  const bool isWin64 = !isWasm32 && triple.isOSWindows();

  auto *voidTy = llvm::Type::getVoidTy(ctx);
  auto *i8Ty = llvm::Type::getInt8Ty(ctx);
  auto *i16Ty = llvm::Type::getInt16Ty(ctx);
  auto *i32Ty = llvm::Type::getInt32Ty(ctx);
  auto *i64Ty = llvm::Type::getInt64Ty(ctx);
  auto *usizeTy = isWasm32 ? i32Ty : i64Ty;
  auto *ptrTy = llvm::PointerType::getUnqual(ctx);
  auto *tsfgValTy = llvm::StructType::create(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, "TsfgVal");

  auto cI32 = [&](int64_t v) { return llvm::ConstantInt::get(i32Ty, static_cast<uint64_t>(v)); };
  auto cI64 = [&](uint64_t v) { return llvm::ConstantInt::get(i64Ty, v); };
  auto cUsize = [&](uint64_t v) { return llvm::ConstantInt::get(usizeTy, v); };
  auto cNull = [&]() { return llvm::ConstantPointerNull::get(ptrTy); };

  auto decl = [&](llvm::StringRef name, llvm::Type *retTy, llvm::ArrayRef<llvm::Type *> ps) {
    return llvm::Function::Create(llvm::FunctionType::get(retTy, ps, false),
                                  llvm::Function::ExternalLinkage, name, &mod);
  };
  auto *fnCreate = decl("tsfg_engine_create", ptrTy, {usizeTy, usizeTy, i32Ty});
  auto *fnDestroy = decl("tsfg_engine_destroy", voidTy, {ptrTy});
  auto *fnReset = decl("tsfg_rt_reset_call", voidTy, {ptrTy, i64Ty, i32Ty});
  auto *fnBoot = decl("tsfg_aot_bootstrap", i32Ty, {ptrTy});
  auto *fnGetTrap = decl("tsfg_rt_get_trap", i32Ty, {ptrTy});
  auto *fnHasExc = decl("tsfg_rt_has_exc", i32Ty, {ptrTy});
  llvm::Function *fnLoadModEx = nullptr;
  llvm::GlobalVariable *gvCompanionBc = nullptr;
  if (!opts.companionBytecode.empty()) {
    fnLoadModEx = decl("tsfg_engine_load_module_ex", ptrTy, {ptrTy, ptrTy, usizeTy, i32Ty});
    auto *bcData = llvm::ConstantDataArray::get(
        ctx, llvm::ArrayRef<uint8_t>(opts.companionBytecode.data(), opts.companionBytecode.size()));
    gvCompanionBc = new llvm::GlobalVariable(
        mod, bcData->getType(), /*isConstant=*/true, llvm::GlobalValue::InternalLinkage,
        bcData, "g_tsfg_companion_tbc");
    gvCompanionBc->setAlignment(llvm::Align(8));
  }

  emitMetadataExports(ctx, mod, isWin64, prog);

  // tsfg_aot_create / tsfg_aot_destroy / tsfg_aot_trap / tsfg_aot_has_exc / tsfg_aot_clear_call_state
  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(ptrTy, {}, false),
                                      llvm::Function::ExternalLinkage, "tsfg_aot_create", &mod);
    markExported(fn, isWin64);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fn);
    auto *okB = llvm::BasicBlock::Create(ctx, "ok", fn);
    auto *retB = llvm::BasicBlock::Create(ctx, "ret", fn);
    llvm::IRBuilder<> b(entry);
    llvm::Value *eng = b.CreateCall(fnCreate, {cUsize(16ULL * 1024ULL * 1024ULL), cUsize(65536ULL), cI32(1)});
    b.CreateCondBr(b.CreateICmpNE(eng, cNull()), okB, retB);
    b.SetInsertPoint(okB);
    b.CreateCall(fnReset, {eng, cI64(100000ULL), cI32(64)});
    if (fnLoadModEx && gvCompanionBc) {
      b.CreateCall(fnLoadModEx, {eng, gvCompanionBc, cUsize(opts.companionBytecode.size()),
                                 cI32(static_cast<int64_t>(1u << 30))});
    }
    b.CreateCall(fnBoot, {eng});
    b.CreateBr(retB);
    b.SetInsertPoint(retB);
    b.CreateRet(eng);
  }
  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(voidTy, {ptrTy}, false),
                                      llvm::Function::ExternalLinkage, "tsfg_aot_destroy", &mod);
    markExported(fn, isWin64);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
    b.CreateCall(fnDestroy, {fn->getArg(0)});
    b.CreateRetVoid();
  }
  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(i32Ty, {ptrTy}, false),
                                      llvm::Function::ExternalLinkage, "tsfg_aot_trap", &mod);
    markExported(fn, isWin64);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
    b.CreateRet(b.CreateCall(fnGetTrap, {fn->getArg(0)}));
  }
  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(i32Ty, {ptrTy}, false),
                                      llvm::Function::ExternalLinkage, "tsfg_aot_has_exc", &mod);
    markExported(fn, isWin64);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
    b.CreateRet(b.CreateCall(fnHasExc, {fn->getArg(0)}));
  }
  {
    auto *fn = llvm::Function::Create(llvm::FunctionType::get(voidTy, {ptrTy, i64Ty, i32Ty}, false),
                                      llvm::Function::ExternalLinkage, "tsfg_aot_clear_call_state", &mod);
    markExported(fn, isWin64);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", fn));
    b.CreateCall(fnReset, {fn->getArg(0), fn->getArg(1), fn->getArg(2)});
    b.CreateRetVoid();
  }

  // Exported `tsfg_hot_export_<name>` + `tsfg_val_<name>` wrappers for every emitted export.
  auto *hotFnTy = llvm::FunctionType::get(i32Ty, {ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, false);
  auto *valFnTy = llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, ptrTy, i32Ty, ptrTy, ptrTy}, false);
  for (const auto &ex : collectShimExports(prog, opts.emitOnlyFnIds)) {
    auto *targetFn = llvm::Function::Create(hotFnTy, llvm::Function::ExternalLinkage, ex.hotSym, &mod);
    auto *hotWrap = llvm::Function::Create(hotFnTy, llvm::Function::ExternalLinkage,
                                           "tsfg_hot_export_" + ex.safeSym, &mod);
    markExported(hotWrap, isWin64);
    {
      llvm::IRBuilder<> b(llvm::BasicBlock::Create(ctx, "entry", hotWrap));
      auto *rv = b.CreateCall(targetFn, {hotWrap->getArg(0), hotWrap->getArg(1), hotWrap->getArg(2),
                                         hotWrap->getArg(3), hotWrap->getArg(4)});
      rv->setTailCall(true);
      b.CreateRet(rv);
    }

    auto *valWrap = llvm::Function::Create(valFnTy, llvm::Function::ExternalLinkage,
                                           "tsfg_val_" + ex.safeSym, &mod);
    markExported(valWrap, isWin64);
    {
      auto *entry = llvm::BasicBlock::Create(ctx, "entry", valWrap);
      auto *condB = llvm::BasicBlock::Create(ctx, "cond", valWrap);
      auto *bodyB = llvm::BasicBlock::Create(ctx, "body", valWrap);
      auto *callB = llvm::BasicBlock::Create(ctx, "call", valWrap);
      llvm::IRBuilder<> b(entry);
      llvm::Value *argvBuf = b.CreateAlloca(llvm::ArrayType::get(tsfgValTy, 64), nullptr, "argv");
      llvm::Value *outVal = b.CreateAlloca(tsfgValTy, nullptr, "out");
      llvm::Value *iPtr = b.CreateAlloca(i32Ty, nullptr, "i");
      b.CreateMemSet(argvBuf, llvm::ConstantInt::get(i8Ty, 0), cUsize(64 * 16), llvm::MaybeAlign(8));
      b.CreateMemSet(outVal, llvm::ConstantInt::get(i8Ty, 0), cUsize(16), llvm::MaybeAlign(8));
      llvm::Value *argc = valWrap->getArg(3);
      llvm::Value *n = b.CreateSelect(b.CreateICmpULT(argc, cI32(64)), argc, cI32(64));
      b.CreateStore(cI32(0), iPtr);
      b.CreateBr(condB);
      b.SetInsertPoint(condB);
      llvm::Value *i = b.CreateLoad(i32Ty, iPtr);
      b.CreateCondBr(b.CreateICmpULT(i, n), bodyB, callB);
      b.SetInsertPoint(bodyB);
      llvm::Value *iIdx = isWasm32 ? static_cast<llvm::Value *>(i) : b.CreateZExt(i, i64Ty);
      llvm::Value *tag = b.CreateLoad(i16Ty, b.CreateGEP(i16Ty, valWrap->getArg(4), iIdx));
      llvm::Value *pay = b.CreateLoad(i64Ty, b.CreateGEP(i64Ty, valWrap->getArg(5), iIdx));
      llvm::Value *slot = b.CreateGEP(tsfgValTy, argvBuf, iIdx);
      b.CreateStore(tag, b.CreateStructGEP(tsfgValTy, slot, 0));
      b.CreateStore(pay, b.CreateStructGEP(tsfgValTy, slot, 3));
      b.CreateStore(b.CreateAdd(i, cI32(1)), iPtr);
      b.CreateBr(condB);
      b.SetInsertPoint(callB);
      b.CreateCall(targetFn, {valWrap->getArg(0), cNull(), argvBuf, n, outVal});
      b.CreateStore(b.CreateLoad(i16Ty, b.CreateStructGEP(tsfgValTy, outVal, 0)), valWrap->getArg(1));
      b.CreateStore(b.CreateLoad(i64Ty, b.CreateStructGEP(tsfgValTy, outVal, 3)), valWrap->getArg(2));
      b.CreateRetVoid();
    }
  }

  return emitModuleToObjectBytes(mod, opts, outObjBytes, errorOut);
}

} // namespace tsfg::unified::cabi
