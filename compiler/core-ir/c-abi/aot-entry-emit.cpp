// SPDX-License-Identifier: MIT
#include "c-abi/aot-entry-emit.h"
#include "unified/aot/aot-loop-simd.h"
#include "unified/aot/aot-module-ctx.h"
#include "llvm/IR/Attributes.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/DerivedTypes.h"
#include "llvm/IR/Function.h"
#include "llvm/IR/IRBuilder.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/LegacyPassManager.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/MC/TargetRegistry.h"
#include "llvm/Support/TargetSelect.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Target/TargetMachine.h"
#include "llvm/Target/TargetOptions.h"
#include "llvm/TargetParser/Triple.h"
#include <mutex>
#include <set>
#include <utility>

namespace tsfg::unified::cabi {

void ensureLlvmX86TargetsInitialized() {
  static std::once_flag once;
  std::call_once(once, []() {
    LLVMInitializeX86TargetInfo();
    LLVMInitializeX86Target();
    LLVMInitializeX86TargetMC();
    LLVMInitializeX86AsmPrinter();
    LLVMInitializeX86AsmParser();
  });
}

void ensureLlvmWebAssemblyTargetsInitialized() {
#ifdef TSFG_HAS_LLVM_WASM_TARGET
  static std::once_flag once;
  std::call_once(once, []() {
    LLVMInitializeWebAssemblyTargetInfo();
    LLVMInitializeWebAssemblyTarget();
    LLVMInitializeWebAssemblyTargetMC();
    LLVMInitializeWebAssemblyAsmPrinter();
    LLVMInitializeWebAssemblyAsmParser();
  });
#endif
}

void ensureLlvmAArch64TargetsInitialized() {
#ifdef TSFG_HAS_LLVM_AARCH64_TARGET
  static std::once_flag once;
  std::call_once(once, []() {
    LLVMInitializeAArch64TargetInfo();
    LLVMInitializeAArch64Target();
    LLVMInitializeAArch64TargetMC();
    LLVMInitializeAArch64AsmPrinter();
    LLVMInitializeAArch64AsmParser();
  });
#endif
}

std::string normalizeAotTargetTriple(llvm::StringRef raw) {
  llvm::StringRef s = raw.trim();
  if (s.empty()) return "x86_64-pc-windows-msvc";
  if (s == "wasm32-web" || s == "wasm32-unknown-unknown" || s.starts_with("wasm32")) {
    return "wasm32-unknown-unknown";
  }
  if (s == "linux-x86_64-gnu" || s == "x86_64-unknown-linux-gnu") {
    return "x86_64-unknown-linux-gnu";
  }
  if (s == "windows-x86_64-msvc" || s == "x86_64-pc-windows-msvc") {
    return "x86_64-pc-windows-msvc";
  }
  if (s == "linux-arm64" || s == "linux-aarch64-gnu" ||
      s == "aarch64-unknown-linux-gnu" || s == "aarch64-linux-gnu") {
    return "aarch64-unknown-linux-gnu";
  }
  if (s == "linux-aarch64-musl" || s == "aarch64-unknown-linux-musl" ||
      s == "aarch64-linux-musl") {
    return "aarch64-unknown-linux-musl";
  }
  if (s == "macos-arm64" || s == "aarch64-apple-darwin" || s == "arm64-apple-darwin" ||
      s == "aarch64-apple-macosx" || s == "arm64-apple-macosx") {
    return "aarch64-apple-macosx13.0.0";
  }
  if (s.starts_with("aarch64-apple-macosx")) {
    return s.str();
  }
  {
    llvm::StringRef tail = s;
    if (tail.consume_front("arm64-apple-macosx")) {
      return tail.empty() ? "aarch64-apple-macosx13.0.0" : ("aarch64-apple-macosx" + tail.str());
    }
  }
  if (s == "android-arm64" || s == "aarch64-linux-android" ||
      s == "aarch64-unknown-linux-android") {
    return "aarch64-linux-android24";
  }
  if (s.starts_with("aarch64-linux-android")) {
    return s.str();
  }
  {
    llvm::StringRef tail = s;
    if (tail.consume_front("aarch64-unknown-linux-android")) {
      return tail.empty() ? "aarch64-linux-android24" : ("aarch64-linux-android" + tail.str());
    }
  }
  if (s == "ios-arm64-sim" || s == "aarch64-apple-ios-simulator" ||
      s == "arm64-apple-ios-simulator" || s == "aarch64-ios-simulator") {
    return "aarch64-apple-ios16.0-simulator";
  }
  if (s.starts_with("aarch64-apple-ios") && s.ends_with("-simulator")) {
    return s.str();
  }
  {
    llvm::StringRef tail = s;
    if (tail.consume_front("arm64-apple-ios") && tail.ends_with("-simulator")) {
      return tail == "-simulator" ? "aarch64-apple-ios16.0-simulator"
                                  : ("aarch64-apple-ios" + tail.str());
    }
  }
  if (s == "ios-arm64" || s == "aarch64-apple-ios" || s == "arm64-apple-ios" ||
      s == "aarch64-ios") {
    return "aarch64-apple-ios16.0";
  }
  if (s.starts_with("aarch64-apple-ios")) {
    return s.str();
  }
  {
    llvm::StringRef tail = s;
    if (tail.consume_front("arm64-apple-ios")) {
      return tail.empty() ? "aarch64-apple-ios16.0" : ("aarch64-apple-ios" + tail.str());
    }
  }
  return s.str();
}

namespace {

constexpr const char *kEntryCpuBaseline = "x86-64-v2";
constexpr const char *kEntryFeaturesV2 = "-avx,-avx2,-avx512f,-fma,-fma4";
constexpr const char *kEntryCpuWasm32 = "mvp";
constexpr const char *kEntryFeaturesWasm32 =
    "+simd128,+bulk-memory,+sign-ext,+nontrapping-fptoint,+mutable-globals,-relaxed-simd,-reference-types,-multivalue";

struct ExportedHotEntry {
  std::string exportName;
  std::string hotSym;
};

std::vector<ExportedHotEntry> collectEmittedExports(const HirProgram &prog,
                                                    const std::vector<std::string> &emitOnlyFnIds) {
  std::set<std::string> filter(emitOnlyFnIds.begin(), emitOnlyFnIds.end());
  std::vector<ExportedHotEntry> out;
  for (const auto &[expName, targetId] : prog.exports) {
    auto fit = prog.fnIndexById.find(targetId);
    if (fit == prog.fnIndexById.end()) continue;
    const auto &hf = prog.functions[fit->second];
    if (hf.kind == "gpu_kernel") continue;
    if (!filter.empty() && !filter.count(hf.id) && !filter.count(hf.name) &&
        !filter.count(expName) && !filter.count(std::to_string(fit->second))) {
      continue;
    }
    out.push_back({expName, "tsfg_hot_" + aot::sanitizeSym(expName)});
  }
  return out;
}

llvm::AllocaInst *createEntryAlloca(llvm::Function *fn, llvm::Type *ty, const llvm::Twine &name,
                                    llvm::Value *arraySize = nullptr) {
  llvm::IRBuilder<> tmp(&fn->getEntryBlock(), fn->getEntryBlock().begin());
  return tmp.CreateAlloca(ty, arraySize, name);
}

struct ExeEntryBuilder {
  llvm::LLVMContext &ctx;
  llvm::Module &mod;
  bool isWin64 = true;
  bool isDarwin = false;

  llvm::Type *voidTy = nullptr;
  llvm::IntegerType *i1Ty = nullptr;
  llvm::IntegerType *i8Ty = nullptr;
  llvm::IntegerType *i16Ty = nullptr;
  llvm::IntegerType *i32Ty = nullptr;
  llvm::IntegerType *i64Ty = nullptr;
  llvm::Type *f32Ty = nullptr;
  llvm::Type *f64Ty = nullptr;
  llvm::PointerType *ptrTy = nullptr;
  llvm::StructType *tsfgValTy = nullptr;
  llvm::StructType *sysvPairTy = nullptr;
  llvm::StructType *timespecTy = nullptr;
  llvm::Attribute sretAttr;

  // Declared C & runtime functions
  llvm::Function *fnEngineCreate = nullptr;
  llvm::Function *fnEngineDestroy = nullptr;
  llvm::Function *fnLoadModuleEx = nullptr;
  llvm::Function *fnResetCall = nullptr;
  llvm::Function *fnGetFuel = nullptr;
  llvm::Function *fnGetTrap = nullptr;
  llvm::Function *fnHasExc = nullptr;
  llvm::Function *fnTakeExc = nullptr;
  llvm::Function *fnAllocStrU16 = nullptr;
  llvm::Function *fnStrLenRt = nullptr;
  llvm::Function *fnStrCharAt = nullptr;
  llvm::Function *fnGcAllocCount = nullptr;
  llvm::Function *fnArenaUsed = nullptr;
  llvm::Function *fnArenaPeak = nullptr;
  llvm::Function *fnBootstrap = nullptr;

  llvm::Function *fnPrintf = nullptr;
  llvm::Function *fnFprintf = nullptr;
  llvm::Function *fnPutchar = nullptr;
  llvm::Function *fnStrcmp = nullptr;
  llvm::Function *fnStrncmp = nullptr;
  llvm::Function *fnStrchr = nullptr;
  llvm::Function *fnStrlen = nullptr;
  llvm::Function *fnStrncpy = nullptr;
  llvm::Function *fnStrtod = nullptr;
  llvm::Function *fnStrtoll = nullptr;
  llvm::Function *fnStrtoull = nullptr;
  llvm::Function *fnAcrtIobFunc = nullptr;
  llvm::GlobalVariable *gvStderr = nullptr;
  llvm::Function *fnQpc = nullptr;
  llvm::Function *fnQpf = nullptr;
  llvm::Function *fnClockGettime = nullptr;

  // Internal helpers
  llvm::Function *fnTrapCodeName = nullptr;
  llvm::Function *fnBenchNowNs = nullptr;
  llvm::Function *fnParseArgToken = nullptr;
  llvm::Function *fnPrintJsonString = nullptr;

  ExeEntryBuilder(llvm::LLVMContext &c, llvm::Module &m, bool win64, bool darwin)
      : ctx(c), mod(m), isWin64(win64), isDarwin(darwin) {
    voidTy = llvm::Type::getVoidTy(ctx);
    i1Ty = llvm::Type::getInt1Ty(ctx);
    i8Ty = llvm::Type::getInt8Ty(ctx);
    i16Ty = llvm::Type::getInt16Ty(ctx);
    i32Ty = llvm::Type::getInt32Ty(ctx);
    i64Ty = llvm::Type::getInt64Ty(ctx);
    f32Ty = llvm::Type::getFloatTy(ctx);
    f64Ty = llvm::Type::getDoubleTy(ctx);
    ptrTy = llvm::PointerType::getUnqual(ctx);
    tsfgValTy = llvm::StructType::create(ctx, {i16Ty, i16Ty, i32Ty, i64Ty}, "TsfgVal");
    sysvPairTy = llvm::StructType::get(ctx, {i64Ty, i64Ty}, false);
    timespecTy = llvm::StructType::get(ctx, {i64Ty, i64Ty}, false);
    sretAttr = llvm::Attribute::getWithStructRetType(ctx, tsfgValTy);
  }

  llvm::Constant *cI16(uint16_t v) { return llvm::ConstantInt::get(i16Ty, v); }
  llvm::Constant *cI32(int64_t v) { return llvm::ConstantInt::get(i32Ty, static_cast<uint64_t>(v)); }
  llvm::Constant *cI64(uint64_t v) { return llvm::ConstantInt::get(i64Ty, v); }
  llvm::Constant *cNull() { return llvm::ConstantPointerNull::get(ptrTy); }

  llvm::Function *declFn(llvm::StringRef name, llvm::Type *retTy,
                         llvm::ArrayRef<llvm::Type *> params, bool isVarArg = false) {
    auto *ft = llvm::FunctionType::get(retTy, params, isVarArg);
    return llvm::Function::Create(ft, llvm::Function::ExternalLinkage, name, &mod);
  }

  llvm::Value *strPtr(llvm::IRBuilder<> &b, llvm::StringRef text, const char *name = ".str") {
    return b.CreateGlobalString(text, name);
  }

  llvm::Value *getStderrStream(llvm::IRBuilder<> &b) {
    if (isWin64) {
      return b.CreateCall(fnAcrtIobFunc, {cI32(2)});
    }
    return b.CreateLoad(ptrTy, gvStderr);
  }

  std::pair<llvm::Value *, llvm::Value *> emitTakeExc(llvm::IRBuilder<> &b, llvm::Function *parent,
                                                      llvm::Value *eng) {
    if (isWin64) {
      llvm::Value *tmp = createEntryAlloca(parent, tsfgValTy, "exc_val");
      auto *call = b.CreateCall(fnTakeExc, {tmp, eng});
      call->addParamAttr(0, sretAttr);
      llvm::Value *tag = b.CreateLoad(i16Ty, b.CreateStructGEP(tsfgValTy, tmp, 0));
      llvm::Value *pay = b.CreateLoad(i64Ty, b.CreateStructGEP(tsfgValTy, tmp, 3));
      return {tag, pay};
    }
    llvm::Value *pair = b.CreateCall(fnTakeExc, {eng});
    llvm::Value *lo = b.CreateExtractValue(pair, 0);
    llvm::Value *hi = b.CreateExtractValue(pair, 1);
    return {b.CreateTrunc(lo, i16Ty), hi};
  }

  void declareExterns() {
    fnEngineCreate = declFn("tsfg_engine_create", ptrTy, {i64Ty, i64Ty, i32Ty});
    fnEngineDestroy = declFn("tsfg_engine_destroy", voidTy, {ptrTy});
    fnLoadModuleEx = declFn("tsfg_engine_load_module_ex", ptrTy, {ptrTy, ptrTy, i64Ty, i32Ty});
    fnResetCall = declFn("tsfg_rt_reset_call", voidTy, {ptrTy, i64Ty, i32Ty});
    fnGetFuel = declFn("tsfg_rt_get_fuel", i64Ty, {ptrTy});
    fnGetTrap = declFn("tsfg_rt_get_trap", i32Ty, {ptrTy});
    fnHasExc = declFn("tsfg_rt_has_exc", i32Ty, {ptrTy});
    if (isWin64) {
      fnTakeExc = declFn("tsfg_rt_take_exc", voidTy, {ptrTy, ptrTy});
      fnTakeExc->addParamAttr(0, sretAttr);
    } else {
      fnTakeExc = declFn("tsfg_rt_take_exc", sysvPairTy, {ptrTy});
    }
    fnAllocStrU16 = declFn("tsfg_rt_alloc_string_u16", ptrTy, {ptrTy, ptrTy, i32Ty});
    fnStrLenRt = declFn("tsfg_rt_string_len", i32Ty, {ptrTy});
    fnStrCharAt = declFn("tsfg_rt_string_char_code_at", i32Ty, {ptrTy, ptrTy, i32Ty});
    fnGcAllocCount = declFn("tsfg_rt_gc_alloc_count", i64Ty, {ptrTy});
    fnArenaUsed = declFn("tsfg_rt_arena_used_bytes", i64Ty, {ptrTy});
    fnArenaPeak = declFn("tsfg_rt_arena_peak_bytes", i64Ty, {ptrTy});
    fnBootstrap = declFn("tsfg_aot_bootstrap", i32Ty, {ptrTy});

    fnPrintf = declFn("printf", i32Ty, {ptrTy}, /*isVarArg=*/true);
    fnFprintf = declFn("fprintf", i32Ty, {ptrTy, ptrTy}, /*isVarArg=*/true);
    fnPutchar = declFn("putchar", i32Ty, {i32Ty});
    fnStrcmp = declFn("strcmp", i32Ty, {ptrTy, ptrTy});
    fnStrncmp = declFn("strncmp", i32Ty, {ptrTy, ptrTy, i64Ty});
    fnStrchr = declFn("strchr", ptrTy, {ptrTy, i32Ty});
    fnStrlen = declFn("strlen", i64Ty, {ptrTy});
    fnStrncpy = declFn("strncpy", ptrTy, {ptrTy, ptrTy, i64Ty});
    fnStrtod = declFn("strtod", f64Ty, {ptrTy, ptrTy});
    fnStrtoll = declFn("strtoll", i64Ty, {ptrTy, ptrTy, i32Ty});
    fnStrtoull = declFn("strtoull", i64Ty, {ptrTy, ptrTy, i32Ty});

    if (isWin64) {
      fnAcrtIobFunc = declFn("__acrt_iob_func", ptrTy, {i32Ty});
      fnQpc = declFn("QueryPerformanceCounter", i32Ty, {ptrTy});
      fnQpf = declFn("QueryPerformanceFrequency", i32Ty, {ptrTy});
    } else {
      gvStderr = new llvm::GlobalVariable(mod, ptrTy, /*isConstant=*/false,
                                          llvm::GlobalValue::ExternalLinkage, nullptr,
                                          isDarwin ? "__stderrp" : "stderr");
      fnClockGettime = declFn("clock_gettime", i32Ty, {i32Ty, ptrTy});
    }
  }

  void emitTrapCodeNameFn() {
    auto *ft = llvm::FunctionType::get(ptrTy, {i32Ty}, false);
    fnTrapCodeName = llvm::Function::Create(ft, llvm::Function::InternalLinkage, "tsfg_trap_code_name", &mod);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fnTrapCodeName);
    auto *defB = llvm::BasicBlock::Create(ctx, "def", fnTrapCodeName);
    llvm::IRBuilder<> b(entry);
    static const char *kNames[18] = {
        "",
        "r01-t-fuel",
        "r01-t-depth",
        "r01-t-divide-zero",
        "r01-t-bounds",
        "r01-t-borrow-conflict",
        "r01-t-span-expired",
        "r01-t-span-readonly",
        "r01-t-span-escape",
        "r01-t-undefined-numeric-use",
        "r01-t-tdz",
        "r01-t-narrow",
        "r05-execution-abort-oom",
        "r01-t-invalid-handle",
        "r01-t-remainder-zero",
        "r01-t-shift-count",
        "r01-t-invalid-utf8",
        "r01-t-capability-denied",
    };
    auto *sw = b.CreateSwitch(fnTrapCodeName->getArg(0), defB, 18);
    for (int i = 0; i < 18; ++i) {
      auto *cb = llvm::BasicBlock::Create(ctx, "c" + std::to_string(i), fnTrapCodeName);
      sw->addCase(llvm::ConstantInt::get(i32Ty, i), cb);
      b.SetInsertPoint(cb);
      b.CreateRet(strPtr(b, kNames[i], "trap_str"));
    }
    b.SetInsertPoint(defB);
    b.CreateRet(strPtr(b, "r01-t-invalid-handle", "trap_def"));
  }

  void emitBenchNowNsFn() {
    auto *ft = llvm::FunctionType::get(i64Ty, {}, false);
    fnBenchNowNs = llvm::Function::Create(ft, llvm::Function::InternalLinkage, "tsfg_bench_now_ns", &mod);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fnBenchNowNs);
    llvm::IRBuilder<> b(entry);
    if (isWin64) {
      llvm::Value *cntPtr = b.CreateAlloca(i64Ty, nullptr, "cnt");
      llvm::Value *freqPtr = b.CreateAlloca(i64Ty, nullptr, "freq");
      b.CreateStore(cI64(0), cntPtr);
      b.CreateStore(cI64(1), freqPtr);
      b.CreateCall(fnQpc, {cntPtr});
      b.CreateCall(fnQpf, {freqPtr});
      llvm::Value *cnt = b.CreateLoad(i64Ty, cntPtr);
      llvm::Value *freq = b.CreateLoad(i64Ty, freqPtr);
      auto *badB = llvm::BasicBlock::Create(ctx, "bad", fnBenchNowNs);
      auto *okB = llvm::BasicBlock::Create(ctx, "ok", fnBenchNowNs);
      b.CreateCondBr(b.CreateICmpSLE(freq, cI64(0)), badB, okB);
      b.SetInsertPoint(badB);
      b.CreateRet(cI64(0));
      b.SetInsertPoint(okB);
      llvm::Value *billion = cI64(1000000000ULL);
      llvm::Value *secPart = b.CreateMul(b.CreateSDiv(cnt, freq), billion);
      llvm::Value *remPart = b.CreateSDiv(b.CreateMul(b.CreateSRem(cnt, freq), billion), freq);
      b.CreateRet(b.CreateAdd(secPart, remPart));
    } else {
      llvm::Value *tsPtr = b.CreateAlloca(timespecTy, nullptr, "ts");
      // CLOCK_MONOTONIC is 6 on Darwin (macOS/iOS) and 1 on Linux/Android.
      b.CreateCall(fnClockGettime, {cI32(isDarwin ? 6 : 1), tsPtr});
      llvm::Value *sec = b.CreateLoad(i64Ty, b.CreateStructGEP(timespecTy, tsPtr, 0));
      llvm::Value *nsec = b.CreateLoad(i64Ty, b.CreateStructGEP(timespecTy, tsPtr, 1));
      b.CreateRet(b.CreateAdd(b.CreateMul(sec, cI64(1000000000ULL)), nsec));
    }
  }

  void emitParseArgTokenFn() {
    auto *ft = llvm::FunctionType::get(voidTy, {ptrTy, ptrTy, ptrTy}, false);
    fnParseArgToken = llvm::Function::Create(ft, llvm::Function::InternalLinkage, "tsfg_parse_arg_token", &mod);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fnParseArgToken);
    llvm::IRBuilder<> b(entry);

    llvm::Value *eng = fnParseArgToken->getArg(0);
    llvm::Value *tok = fnParseArgToken->getArg(1);
    llvm::Value *outVal = fnParseArgToken->getArg(2);

    auto storeVal = [&](uint16_t tag, llvm::Value *pay) {
      b.CreateStore(cI16(tag), b.CreateStructGEP(tsfgValTy, outVal, 0));
      b.CreateStore(cI16(0), b.CreateStructGEP(tsfgValTy, outVal, 1));
      b.CreateStore(cI32(0), b.CreateStructGEP(tsfgValTy, outVal, 2));
      b.CreateStore(pay, b.CreateStructGEP(tsfgValTy, outVal, 3));
      b.CreateRetVoid();
    };

    auto matchExact = [&](llvm::StringRef lit, uint16_t tag, uint64_t pay) {
      llvm::Value *eq = b.CreateICmpEQ(b.CreateCall(fnStrcmp, {tok, strPtr(b, lit)}), cI32(0));
      auto *hitB = llvm::BasicBlock::Create(ctx, "hit", fnParseArgToken);
      auto *nextB = llvm::BasicBlock::Create(ctx, "next", fnParseArgToken);
      b.CreateCondBr(eq, hitB, nextB);
      b.SetInsertPoint(hitB);
      storeVal(tag, cI64(pay));
      b.SetInsertPoint(nextB);
    };

    auto matchPrefix = [&](llvm::StringRef pfx, auto &&onHit) {
      llvm::Value *eq =
          b.CreateICmpEQ(b.CreateCall(fnStrncmp, {tok, strPtr(b, pfx), cI64(pfx.size())}), cI32(0));
      auto *hitB = llvm::BasicBlock::Create(ctx, "pfx_hit", fnParseArgToken);
      auto *nextB = llvm::BasicBlock::Create(ctx, "pfx_next", fnParseArgToken);
      b.CreateCondBr(eq, hitB, nextB);
      b.SetInsertPoint(hitB);
      llvm::Value *rest = b.CreateGEP(i8Ty, tok, cI64(pfx.size()));
      onHit(rest);
      b.SetInsertPoint(nextB);
    };

    matchExact("undefined", 0, 0);
    matchExact("null", 1, 0);
    matchExact("true", 2, 1);
    matchExact("bool:true", 2, 1);
    matchExact("false", 2, 0);
    matchExact("bool:false", 2, 0);

    // string:<ascii/bytes>
    matchPrefix("string:", [&](llvm::Value *s) {
      llvm::Value *u16Arr = createEntryAlloca(fnParseArgToken, llvm::ArrayType::get(i16Ty, 1024), "u16buf");
      llvm::Value *slen64 = b.CreateCall(fnStrlen, {s});
      llvm::Value *slen = b.CreateTrunc(slen64, i32Ty);
      llvm::Value *n = b.CreateSelect(b.CreateICmpULT(slen, cI32(1024)), slen, cI32(1024));
      llvm::Value *kPtr = createEntryAlloca(fnParseArgToken, i32Ty, "k");
      b.CreateStore(cI32(0), kPtr);
      auto *condB = llvm::BasicBlock::Create(ctx, "str_c", fnParseArgToken);
      auto *bodyB = llvm::BasicBlock::Create(ctx, "str_b", fnParseArgToken);
      auto *doneB = llvm::BasicBlock::Create(ctx, "str_d", fnParseArgToken);
      b.CreateBr(condB);
      b.SetInsertPoint(condB);
      llvm::Value *k = b.CreateLoad(i32Ty, kPtr);
      b.CreateCondBr(b.CreateICmpULT(k, n), bodyB, doneB);
      b.SetInsertPoint(bodyB);
      llvm::Value *k64 = b.CreateZExt(k, i64Ty);
      llvm::Value *ch = b.CreateLoad(i8Ty, b.CreateGEP(i8Ty, s, k64));
      b.CreateStore(b.CreateZExt(ch, i16Ty), b.CreateGEP(i16Ty, u16Arr, k64));
      b.CreateStore(b.CreateAdd(k, cI32(1)), kPtr);
      b.CreateBr(condB);
      b.SetInsertPoint(doneB);
      llvm::Value *sobj = b.CreateCall(fnAllocStrU16, {eng, u16Arr, n});
      storeVal(9, b.CreatePtrToInt(sobj, i64Ty));
    });

    matchPrefix("f64:", [&](llvm::Value *rest) {
      llvm::Value *d = b.CreateCall(fnStrtod, {rest, cNull()});
      storeVal(4, b.CreateBitCast(d, i64Ty));
    });
    matchPrefix("f32:", [&](llvm::Value *rest) {
      llvm::Value *f = b.CreateFPTrunc(b.CreateCall(fnStrtod, {rest, cNull()}), f32Ty);
      storeVal(13, b.CreateZExt(b.CreateBitCast(f, i32Ty), i64Ty));
    });
    matchPrefix("f16:", [&](llvm::Value *rest) {
      llvm::Value *f = b.CreateFPTrunc(b.CreateCall(fnStrtod, {rest, cNull()}), f32Ty);
      storeVal(13, b.CreateZExt(b.CreateBitCast(f, i32Ty), i64Ty));
    });
    matchPrefix("i64:", [&](llvm::Value *rest) {
      storeVal(10, b.CreateCall(fnStrtoll, {rest, cNull(), cI32(10)}));
    });
    matchPrefix("isize:", [&](llvm::Value *rest) {
      storeVal(10, b.CreateCall(fnStrtoll, {rest, cNull(), cI32(10)}));
    });
    matchPrefix("u64:", [&](llvm::Value *rest) {
      storeVal(12, b.CreateCall(fnStrtoull, {rest, cNull(), cI32(10)}));
    });
    matchPrefix("usize:", [&](llvm::Value *rest) {
      storeVal(12, b.CreateCall(fnStrtoull, {rest, cNull(), cI32(10)}));
    });
    matchPrefix("u32:", [&](llvm::Value *rest) {
      llvm::Value *v = b.CreateCall(fnStrtoull, {rest, cNull(), cI32(10)});
      storeVal(11, b.CreateZExt(b.CreateTrunc(v, i32Ty), i64Ty));
    });
    matchPrefix("u16:", [&](llvm::Value *rest) {
      llvm::Value *v = b.CreateCall(fnStrtoull, {rest, cNull(), cI32(10)});
      storeVal(11, b.CreateZExt(b.CreateTrunc(v, i16Ty), i64Ty));
    });
    matchPrefix("u8:", [&](llvm::Value *rest) {
      llvm::Value *v = b.CreateCall(fnStrtoull, {rest, cNull(), cI32(10)});
      storeVal(11, b.CreateZExt(b.CreateTrunc(v, i8Ty), i64Ty));
    });
    matchPrefix("i32:", [&](llvm::Value *rest) {
      llvm::Value *v = b.CreateCall(fnStrtoll, {rest, cNull(), cI32(10)});
      storeVal(3, b.CreateZExt(b.CreateTrunc(v, i32Ty), i64Ty));
    });
    matchPrefix("i16:", [&](llvm::Value *rest) {
      llvm::Value *v = b.CreateCall(fnStrtoll, {rest, cNull(), cI32(10)});
      storeVal(3, b.CreateZExt(b.CreateSExt(b.CreateTrunc(v, i16Ty), i32Ty), i64Ty));
    });
    matchPrefix("i8:", [&](llvm::Value *rest) {
      llvm::Value *v = b.CreateCall(fnStrtoll, {rest, cNull(), cI32(10)});
      storeVal(3, b.CreateZExt(b.CreateSExt(b.CreateTrunc(v, i8Ty), i32Ty), i64Ty));
    });

    // Default bare decimal integer -> i32
    llvm::Value *defV = b.CreateCall(fnStrtoll, {tok, cNull(), cI32(10)});
    storeVal(3, b.CreateZExt(b.CreateTrunc(defV, i32Ty), i64Ty));
  }

  void emitPrintJsonStringFn() {
    auto *ft = llvm::FunctionType::get(voidTy, {ptrTy, ptrTy}, false);
    fnPrintJsonString =
        llvm::Function::Create(ft, llvm::Function::InternalLinkage, "tsfg_print_json_string", &mod);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", fnPrintJsonString);
    llvm::IRBuilder<> b(entry);

    llvm::Value *eng = fnPrintJsonString->getArg(0);
    llvm::Value *sptr = fnPrintJsonString->getArg(1);

    auto *nonNullB = llvm::BasicBlock::Create(ctx, "nonnull", fnPrintJsonString);
    auto *gotLenB = llvm::BasicBlock::Create(ctx, "gotlen", fnPrintJsonString);
    llvm::Value *slenPtr = createEntryAlloca(fnPrintJsonString, i32Ty, "slen");
    b.CreateStore(cI32(0), slenPtr);
    b.CreateCondBr(b.CreateICmpNE(sptr, cNull()), nonNullB, gotLenB);
    b.SetInsertPoint(nonNullB);
    b.CreateStore(b.CreateCall(fnStrLenRt, {sptr}), slenPtr);
    b.CreateBr(gotLenB);

    b.SetInsertPoint(gotLenB);
    llvm::Value *slen = b.CreateLoad(i32Ty, slenPtr);
    b.CreateCall(fnPrintf, {strPtr(b, ",\"str\":\"")});

    llvm::Value *siPtr = createEntryAlloca(fnPrintJsonString, i32Ty, "si");
    b.CreateStore(cI32(0), siPtr);
    auto *loopC = llvm::BasicBlock::Create(ctx, "c_cond", fnPrintJsonString);
    auto *loopB = llvm::BasicBlock::Create(ctx, "c_body", fnPrintJsonString);
    auto *loopInc = llvm::BasicBlock::Create(ctx, "c_inc", fnPrintJsonString);
    auto *loopEnd = llvm::BasicBlock::Create(ctx, "c_end", fnPrintJsonString);
    b.CreateBr(loopC);

    b.SetInsertPoint(loopC);
    llvm::Value *si = b.CreateLoad(i32Ty, siPtr);
    b.CreateCondBr(b.CreateICmpULT(si, slen), loopB, loopEnd);

    b.SetInsertPoint(loopB);
    llvm::Value *cu = b.CreateAnd(b.CreateCall(fnStrCharAt, {eng, sptr, si}), cI32(0xFFFF));

    auto emitEsc = [&](int32_t code, llvm::StringRef esc) {
      auto *hitB = llvm::BasicBlock::Create(ctx, "esc", fnPrintJsonString);
      auto *nextB = llvm::BasicBlock::Create(ctx, "nesc", fnPrintJsonString);
      b.CreateCondBr(b.CreateICmpEQ(cu, cI32(code)), hitB, nextB);
      b.SetInsertPoint(hitB);
      b.CreateCall(fnPrintf, {strPtr(b, "%s"), strPtr(b, esc)});
      b.CreateBr(loopInc);
      b.SetInsertPoint(nextB);
    };
    emitEsc('"', "\\\"");
    emitEsc('\\', "\\\\");
    emitEsc('\b', "\\b");
    emitEsc('\f', "\\f");
    emitEsc('\n', "\\n");
    emitEsc('\r', "\\r");
    emitEsc('\t', "\\t");

    // cu < 0x20 -> \u%04x
    {
      auto *hitB = llvm::BasicBlock::Create(ctx, "ctrl", fnPrintJsonString);
      auto *nextB = llvm::BasicBlock::Create(ctx, "nctrl", fnPrintJsonString);
      b.CreateCondBr(b.CreateICmpULT(cu, cI32(0x20)), hitB, nextB);
      b.SetInsertPoint(hitB);
      b.CreateCall(fnPrintf, {strPtr(b, "\\u%04x"), cu});
      b.CreateBr(loopInc);
      b.SetInsertPoint(nextB);
    }
    // cu < 0x80 -> putchar(cu)
    {
      auto *hitB = llvm::BasicBlock::Create(ctx, "asc", fnPrintJsonString);
      auto *nextB = llvm::BasicBlock::Create(ctx, "nasc", fnPrintJsonString);
      b.CreateCondBr(b.CreateICmpULT(cu, cI32(0x80)), hitB, nextB);
      b.SetInsertPoint(hitB);
      b.CreateCall(fnPutchar, {cu});
      b.CreateBr(loopInc);
      b.SetInsertPoint(nextB);
    }
    // High surrogate 0xD800..0xDBFF
    {
      llvm::Value *isHi =
          b.CreateAnd(b.CreateICmpUGE(cu, cI32(0xD800)), b.CreateICmpULE(cu, cI32(0xDBFF)));
      llvm::Value *hasNext = b.CreateICmpULT(b.CreateAdd(si, cI32(1)), slen);
      auto *hiB = llvm::BasicBlock::Create(ctx, "hi", fnPrintJsonString);
      auto *notHiB = llvm::BasicBlock::Create(ctx, "nhi", fnPrintJsonString);
      b.CreateCondBr(b.CreateAnd(isHi, hasNext), hiB, notHiB);

      b.SetInsertPoint(hiB);
      llvm::Value *lo = b.CreateAnd(b.CreateCall(fnStrCharAt, {eng, sptr, b.CreateAdd(si, cI32(1))}),
                                    cI32(0xFFFF));
      llvm::Value *isLo =
          b.CreateAnd(b.CreateICmpUGE(lo, cI32(0xDC00)), b.CreateICmpULE(lo, cI32(0xDFFF)));
      auto *pairB = llvm::BasicBlock::Create(ctx, "pair", fnPrintJsonString);
      auto *loneHiB = llvm::BasicBlock::Create(ctx, "lonehi", fnPrintJsonString);
      b.CreateCondBr(isLo, pairB, loneHiB);

      b.SetInsertPoint(pairB);
      llvm::Value *hiPart = b.CreateShl(b.CreateSub(cu, cI32(0xD800)), cI32(10));
      llvm::Value *loPart = b.CreateSub(lo, cI32(0xDC00));
      llvm::Value *cp = b.CreateAdd(cI32(0x10000), b.CreateOr(hiPart, loPart));
      b.CreateCall(fnPutchar, {b.CreateOr(cI32(0xF0), b.CreateLShr(cp, cI32(18)))});
      b.CreateCall(fnPutchar, {b.CreateOr(cI32(0x80), b.CreateAnd(b.CreateLShr(cp, cI32(12)), cI32(0x3F)))});
      b.CreateCall(fnPutchar, {b.CreateOr(cI32(0x80), b.CreateAnd(b.CreateLShr(cp, cI32(6)), cI32(0x3F)))});
      b.CreateCall(fnPutchar, {b.CreateOr(cI32(0x80), b.CreateAnd(cp, cI32(0x3F)))});
      b.CreateStore(b.CreateAdd(si, cI32(1)), siPtr);
      b.CreateBr(loopInc);

      b.SetInsertPoint(loneHiB);
      b.CreateCall(fnPrintf, {strPtr(b, "\\u%04x"), cu});
      b.CreateBr(loopInc);

      b.SetInsertPoint(notHiB);
    }
    // Lone surrogate 0xD800..0xDFFF
    {
      llvm::Value *isSurr =
          b.CreateAnd(b.CreateICmpUGE(cu, cI32(0xD800)), b.CreateICmpULE(cu, cI32(0xDFFF)));
      auto *surrB = llvm::BasicBlock::Create(ctx, "surr", fnPrintJsonString);
      auto *nsurrB = llvm::BasicBlock::Create(ctx, "nsurr", fnPrintJsonString);
      b.CreateCondBr(isSurr, surrB, nsurrB);
      b.SetInsertPoint(surrB);
      b.CreateCall(fnPrintf, {strPtr(b, "\\u%04x"), cu});
      b.CreateBr(loopInc);
      b.SetInsertPoint(nsurrB);
    }
    // cu < 0x800 (2-byte UTF-8) else 3-byte UTF-8
    {
      auto *b2 = llvm::BasicBlock::Create(ctx, "u2", fnPrintJsonString);
      auto *b3 = llvm::BasicBlock::Create(ctx, "u3", fnPrintJsonString);
      b.CreateCondBr(b.CreateICmpULT(cu, cI32(0x800)), b2, b3);
      b.SetInsertPoint(b2);
      b.CreateCall(fnPutchar, {b.CreateOr(cI32(0xC0), b.CreateLShr(cu, cI32(6)))});
      b.CreateCall(fnPutchar, {b.CreateOr(cI32(0x80), b.CreateAnd(cu, cI32(0x3F)))});
      b.CreateBr(loopInc);
      b.SetInsertPoint(b3);
      b.CreateCall(fnPutchar, {b.CreateOr(cI32(0xE0), b.CreateLShr(cu, cI32(12)))});
      b.CreateCall(fnPutchar, {b.CreateOr(cI32(0x80), b.CreateAnd(b.CreateLShr(cu, cI32(6)), cI32(0x3F)))});
      b.CreateCall(fnPutchar, {b.CreateOr(cI32(0x80), b.CreateAnd(cu, cI32(0x3F)))});
      b.CreateBr(loopInc);
    }

    b.SetInsertPoint(loopInc);
    b.CreateStore(b.CreateAdd(b.CreateLoad(i32Ty, siPtr), cI32(1)), siPtr);
    b.CreateBr(loopC);

    b.SetInsertPoint(loopEnd);
    b.CreateCall(fnPrintf, {strPtr(b, "\",\"stringLen\":%u,\"stringUnits\":["), slen});
    b.CreateStore(cI32(0), siPtr);
    auto *uCond = llvm::BasicBlock::Create(ctx, "u_cond", fnPrintJsonString);
    auto *uBody = llvm::BasicBlock::Create(ctx, "u_body", fnPrintJsonString);
    auto *uComma = llvm::BasicBlock::Create(ctx, "u_comma", fnPrintJsonString);
    auto *uPrint = llvm::BasicBlock::Create(ctx, "u_print", fnPrintJsonString);
    auto *uDone = llvm::BasicBlock::Create(ctx, "u_done", fnPrintJsonString);
    b.CreateBr(uCond);

    b.SetInsertPoint(uCond);
    llvm::Value *ui = b.CreateLoad(i32Ty, siPtr);
    b.CreateCondBr(b.CreateICmpULT(ui, slen), uBody, uDone);
    b.SetInsertPoint(uBody);
    b.CreateCondBr(b.CreateICmpUGT(ui, cI32(0)), uComma, uPrint);
    b.SetInsertPoint(uComma);
    b.CreateCall(fnPutchar, {cI32(',')});
    b.CreateBr(uPrint);
    b.SetInsertPoint(uPrint);
    llvm::Value *ucu = b.CreateAnd(b.CreateCall(fnStrCharAt, {eng, sptr, ui}), cI32(0xFFFF));
    b.CreateCall(fnPrintf, {strPtr(b, "%u"), ucu});
    b.CreateStore(b.CreateAdd(ui, cI32(1)), siPtr);
    b.CreateBr(uCond);

    b.SetInsertPoint(uDone);
    b.CreateCall(fnPutchar, {cI32(']')});
    b.CreateRetVoid();
  }

  void emitMainFn(const std::string &defaultEntry, const std::vector<ExportedHotEntry> &exports,
                  const std::vector<uint8_t> &companionBytecode) {
    auto *hotFnTy = llvm::FunctionType::get(i32Ty, {ptrTy, ptrTy, ptrTy, i32Ty, ptrTy}, false);
    std::vector<std::pair<std::string, llvm::Function *>> exportFns;
    exportFns.reserve(exports.size());
    for (const auto &ex : exports) {
      auto *f = llvm::Function::Create(hotFnTy, llvm::Function::ExternalLinkage, ex.hotSym, &mod);
      exportFns.emplace_back(ex.exportName, f);
    }

    auto *mainTy = llvm::FunctionType::get(i32Ty, {i32Ty, ptrTy}, false);
    auto *mainFn = llvm::Function::Create(mainTy, llvm::Function::ExternalLinkage, "main", &mod);
    auto *entry = llvm::BasicBlock::Create(ctx, "entry", mainFn);
    llvm::IRBuilder<> b(entry);

    llvm::Value *argc = mainFn->getArg(0);
    llvm::Value *argv = mainFn->getArg(1);

    // Local state allocas in entry block.
    llvm::Value *entryNamePtr = b.CreateAlloca(ptrTy, nullptr, "entry_name");
    llvm::Value *argsCsvPtr = b.CreateAlloca(ptrTy, nullptr, "args_csv");
    llvm::Value *fuelPtr = b.CreateAlloca(i64Ty, nullptr, "fuel");
    llvm::Value *benchItersPtr = b.CreateAlloca(i32Ty, nullptr, "bench_iters");
    llvm::Value *benchWarmupPtr = b.CreateAlloca(i32Ty, nullptr, "bench_warmup");
    llvm::Value *iPtr = b.CreateAlloca(i32Ty, nullptr, "arg_i");
    llvm::Value *callArgsArr = b.CreateAlloca(llvm::ArrayType::get(tsfgValTy, 64), nullptr, "call_args");
    llvm::Value *argCountPtr = b.CreateAlloca(i32Ty, nullptr, "arg_count");
    llvm::Value *csvBuf = b.CreateAlloca(llvm::ArrayType::get(i8Ty, 4096), nullptr, "csv_buf");
    llvm::Value *curTokPtr = b.CreateAlloca(ptrTy, nullptr, "cur_tok");
    llvm::Value *entryFnPtr = b.CreateAlloca(ptrTy, nullptr, "entry_fn");
    llvm::Value *outValPtr = b.CreateAlloca(tsfgValTy, nullptr, "out_val");
    llvm::Value *benchOutPtr = b.CreateAlloca(tsfgValTy, nullptr, "bench_out");
    llvm::Value *benchNsPtr = b.CreateAlloca(i64Ty, nullptr, "bench_ns");
    llvm::Function *fnSetGcStress = declFn("tsfg_rt_set_gc_stress", voidTy, {ptrTy, i32Ty});
    llvm::Value *gcStressPtr = b.CreateAlloca(i32Ty, nullptr, "gc_stress");
    llvm::Value *exitCodePtr = b.CreateAlloca(i32Ty, nullptr, "exit_code");

    b.CreateStore(strPtr(b, defaultEntry.empty() ? "main" : defaultEntry, "def_entry"), entryNamePtr);
    b.CreateStore(cNull(), argsCsvPtr);
    b.CreateStore(cI64(100000ULL), fuelPtr);
    b.CreateStore(cI32(0), benchItersPtr);
    b.CreateStore(cI32(0), benchWarmupPtr);
    b.CreateStore(cI32(1), iPtr);
    b.CreateStore(cI32(0), argCountPtr);
    b.CreateStore(cNull(), entryFnPtr);
    b.CreateStore(cI64(0), benchNsPtr);
    b.CreateStore(cI32(0), gcStressPtr);
    b.CreateStore(cI32(0), exitCodePtr);
    b.CreateMemSet(callArgsArr, llvm::ConstantInt::get(i8Ty, 0), 64 * 16, llvm::MaybeAlign(8));
    b.CreateMemSet(outValPtr, llvm::ConstantInt::get(i8Ty, 0), 16, llvm::MaybeAlign(8));

    // CLI loop: parse --entry, --args, --fuel, --bench-iters, --bench-warmup
    auto *cliCond = llvm::BasicBlock::Create(ctx, "cli_cond", mainFn);
    auto *cliBody = llvm::BasicBlock::Create(ctx, "cli_body", mainFn);
    auto *cliNext = llvm::BasicBlock::Create(ctx, "cli_next", mainFn);
    auto *cliDone = llvm::BasicBlock::Create(ctx, "cli_done", mainFn);
    b.CreateBr(cliCond);

    b.SetInsertPoint(cliCond);
    llvm::Value *ci = b.CreateLoad(i32Ty, iPtr);
    b.CreateCondBr(b.CreateICmpSLT(ci, argc), cliBody, cliDone);

    b.SetInsertPoint(cliBody);
    llvm::Value *argI = b.CreateLoad(ptrTy, b.CreateGEP(ptrTy, argv, b.CreateSExt(ci, i64Ty)));
    llvm::Value *hasNext = b.CreateICmpSLT(b.CreateAdd(ci, cI32(1)), argc);

    auto matchFlag = [&](llvm::StringRef flag, auto &&onMatch) {
      llvm::Value *eq = b.CreateICmpEQ(b.CreateCall(fnStrcmp, {argI, strPtr(b, flag)}), cI32(0));
      auto *hitB = llvm::BasicBlock::Create(ctx, "flag_hit", mainFn);
      auto *missB = llvm::BasicBlock::Create(ctx, "flag_miss", mainFn);
      b.CreateCondBr(b.CreateAnd(eq, hasNext), hitB, missB);
      b.SetInsertPoint(hitB);
      llvm::Value *nextI = b.CreateAdd(ci, cI32(1));
      b.CreateStore(nextI, iPtr);
      llvm::Value *valStr = b.CreateLoad(ptrTy, b.CreateGEP(ptrTy, argv, b.CreateSExt(nextI, i64Ty)));
      onMatch(valStr);
      b.CreateBr(cliNext);
      b.SetInsertPoint(missB);
    };

    matchFlag("--entry", [&](llvm::Value *v) { b.CreateStore(v, entryNamePtr); });
    matchFlag("--args", [&](llvm::Value *v) { b.CreateStore(v, argsCsvPtr); });
    matchFlag("--fuel", [&](llvm::Value *v) {
      b.CreateStore(b.CreateCall(fnStrtoull, {v, cNull(), cI32(10)}), fuelPtr);
    });
    matchFlag("--bench-iters", [&](llvm::Value *v) {
      b.CreateStore(b.CreateTrunc(b.CreateCall(fnStrtoull, {v, cNull(), cI32(10)}), i32Ty), benchItersPtr);
    });
    matchFlag("--bench-warmup", [&](llvm::Value *v) {
      b.CreateStore(b.CreateTrunc(b.CreateCall(fnStrtoull, {v, cNull(), cI32(10)}), i32Ty), benchWarmupPtr);
    });
    {
      llvm::Value *isStress = b.CreateICmpEQ(b.CreateCall(fnStrcmp, {argI, strPtr(b, "--gc-stress")}), cI32(0));
      auto *sHitB = llvm::BasicBlock::Create(ctx, "stress_hit", mainFn);
      auto *sMissB = llvm::BasicBlock::Create(ctx, "stress_miss", mainFn);
      b.CreateCondBr(isStress, sHitB, sMissB);
      b.SetInsertPoint(sHitB);
      b.CreateStore(cI32(1), gcStressPtr);
      b.CreateBr(cliNext);
      b.SetInsertPoint(sMissB);
    }
    b.CreateBr(cliNext);

    b.SetInsertPoint(cliNext);
    b.CreateStore(b.CreateAdd(b.CreateLoad(i32Ty, iPtr), cI32(1)), iPtr);
    b.CreateBr(cliCond);

    // Create runtime engine
    b.SetInsertPoint(cliDone);
    llvm::Value *eng = b.CreateCall(fnEngineCreate, {cI64(16ULL * 1024ULL * 1024ULL), cI64(65536ULL), cI32(1)});
    auto *engFailB = llvm::BasicBlock::Create(ctx, "eng_fail", mainFn);
    auto *engOkB = llvm::BasicBlock::Create(ctx, "eng_ok", mainFn);
    b.CreateCondBr(b.CreateICmpEQ(eng, cNull()), engFailB, engOkB);

    b.SetInsertPoint(engFailB);
    b.CreateCall(fnFprintf, {getStderrStream(b), strPtr(b, "tsfg-aot: failed to create runtime engine\n")});
    b.CreateRet(cI32(11));

    b.SetInsertPoint(engOkB);
    b.CreateCall(fnSetGcStress, {eng, b.CreateLoad(i32Ty, gcStressPtr)});
    llvm::Value *fuel = b.CreateLoad(i64Ty, fuelPtr);
    b.CreateCall(fnResetCall, {eng, fuel, cI32(64)});

    // Parse comma-separated --args into call_args[64]
    llvm::Value *argsCsv = b.CreateLoad(ptrTy, argsCsvPtr);
    auto *csvCheckB = llvm::BasicBlock::Create(ctx, "csv_check", mainFn);
    auto *csvStartB = llvm::BasicBlock::Create(ctx, "csv_start", mainFn);
    auto *csvCondB = llvm::BasicBlock::Create(ctx, "csv_cond", mainFn);
    auto *csvBodyB = llvm::BasicBlock::Create(ctx, "csv_body", mainFn);
    auto *csvDoneB = llvm::BasicBlock::Create(ctx, "csv_done", mainFn);
    b.CreateCondBr(b.CreateICmpNE(argsCsv, cNull()), csvCheckB, csvDoneB);

    b.SetInsertPoint(csvCheckB);
    llvm::Value *firstCh = b.CreateLoad(i8Ty, argsCsv);
    b.CreateCondBr(b.CreateICmpNE(firstCh, llvm::ConstantInt::get(i8Ty, 0)), csvStartB, csvDoneB);

    b.SetInsertPoint(csvStartB);
    b.CreateCall(fnStrncpy, {csvBuf, argsCsv, cI64(4095)});
    b.CreateStore(llvm::ConstantInt::get(i8Ty, 0), b.CreateGEP(i8Ty, csvBuf, cI64(4095)));
    b.CreateStore(csvBuf, curTokPtr);
    b.CreateBr(csvCondB);

    b.SetInsertPoint(csvCondB);
    llvm::Value *p = b.CreateLoad(ptrTy, curTokPtr);
    llvm::Value *ac = b.CreateLoad(i32Ty, argCountPtr);
    auto *csvCheckChB = llvm::BasicBlock::Create(ctx, "csv_chkch", mainFn);
    b.CreateCondBr(b.CreateAnd(b.CreateICmpNE(p, cNull()), b.CreateICmpSLT(ac, cI32(64))),
                   csvCheckChB, csvDoneB);
    b.SetInsertPoint(csvCheckChB);
    b.CreateCondBr(b.CreateICmpNE(b.CreateLoad(i8Ty, p), llvm::ConstantInt::get(i8Ty, 0)),
                   csvBodyB, csvDoneB);

    b.SetInsertPoint(csvBodyB);
    llvm::Value *comma = b.CreateCall(fnStrchr, {p, cI32(',')});
    auto *hasCommaB = llvm::BasicBlock::Create(ctx, "has_comma", mainFn);
    auto *noCommaB = llvm::BasicBlock::Create(ctx, "no_comma", mainFn);
    auto *afterCommaB = llvm::BasicBlock::Create(ctx, "after_comma", mainFn);
    b.CreateCondBr(b.CreateICmpNE(comma, cNull()), hasCommaB, noCommaB);
    b.SetInsertPoint(hasCommaB);
    b.CreateStore(llvm::ConstantInt::get(i8Ty, 0), comma);
    llvm::Value *nextTok = b.CreateGEP(i8Ty, comma, cI64(1));
    b.CreateBr(afterCommaB);
    b.SetInsertPoint(noCommaB);
    b.CreateBr(afterCommaB);
    b.SetInsertPoint(afterCommaB);
    auto *nextTokPhi = b.CreatePHI(ptrTy, 2);
    nextTokPhi->addIncoming(nextTok, hasCommaB);
    nextTokPhi->addIncoming(cNull(), noCommaB);

    llvm::Value *slotPtr = b.CreateGEP(tsfgValTy, callArgsArr, b.CreateSExt(ac, i64Ty));
    b.CreateCall(fnParseArgToken, {eng, p, slotPtr});
    b.CreateStore(b.CreateAdd(ac, cI32(1)), argCountPtr);
    b.CreateStore(nextTokPhi, curTokPtr);
    b.CreateBr(csvCondB);

    // Bootstrap module (load embedded companion VM bytecode first if mixed-tier!)
    b.SetInsertPoint(csvDoneB);
    if (!companionBytecode.empty()) {
      auto *bcData = llvm::ConstantDataArray::get(
          ctx, llvm::ArrayRef<uint8_t>(companionBytecode.data(), companionBytecode.size()));
      auto *bcGv = new llvm::GlobalVariable(
          mod, bcData->getType(), /*isConstant=*/true, llvm::GlobalValue::InternalLinkage,
          bcData, "g_tsfg_companion_tbc");
      bcGv->setAlignment(llvm::Align(8));
      b.CreateCall(fnLoadModuleEx, {eng, bcGv, cI64(companionBytecode.size()),
                                    cI32(static_cast<int64_t>(1u << 30))});
    }
    b.CreateCall(fnBootstrap, {eng});
    llvm::Value *btr = b.CreateCall(fnGetTrap, {eng});
    auto *bootTrapB = llvm::BasicBlock::Create(ctx, "boot_trap", mainFn);
    auto *bootCheckExcB = llvm::BasicBlock::Create(ctx, "boot_chk_exc", mainFn);
    b.CreateCondBr(b.CreateICmpNE(btr, cI32(0)), bootTrapB, bootCheckExcB);

    b.SetInsertPoint(bootTrapB);
    {
      llvm::Value *rem = b.CreateCall(fnGetFuel, {eng});
      llvm::Value *cons = b.CreateSelect(b.CreateICmpUGE(fuel, rem), b.CreateSub(fuel, rem), cI64(0));
      llvm::Value *tname = b.CreateCall(fnTrapCodeName, {btr});
      b.CreateCall(fnPrintf,
                   {strPtr(b, "{\"status\":\"trap\",\"trap\":%d,\"code\":\"%s\",\"fuelConsumed\":%llu}\n"),
                    btr, tname, cons});
      b.CreateCall(fnEngineDestroy, {eng});
      b.CreateRet(cI32(2));
    }

    b.SetInsertPoint(bootCheckExcB);
    auto *bootExcB = llvm::BasicBlock::Create(ctx, "boot_exc", mainFn);
    auto *dispatchB = llvm::BasicBlock::Create(ctx, "dispatch", mainFn);
    b.CreateCondBr(b.CreateICmpNE(b.CreateCall(fnHasExc, {eng}), cI32(0)), bootExcB, dispatchB);

    b.SetInsertPoint(bootExcB);
    {
      auto [exTag, exPay] = emitTakeExc(b, mainFn, eng);
      llvm::Value *rem = b.CreateCall(fnGetFuel, {eng});
      llvm::Value *cons = b.CreateSelect(b.CreateICmpUGE(fuel, rem), b.CreateSub(fuel, rem), cI64(0));
      llvm::Value *exTag32 = b.CreateZExt(exTag, i32Ty);
      llvm::Value *exI32 =
          b.CreateSelect(b.CreateICmpEQ(exTag, cI16(9)), cI32(0), b.CreateTrunc(exPay, i32Ty));
      b.CreateCall(
          fnPrintf,
          {strPtr(b, "{\"status\":\"managed_exception\",\"code\":\"r01-e-uncaught\",\"tag\":%u,\"i32\":%d,\"fuelConsumed\":%llu}\n"),
           exTag32, exI32, cons});
      b.CreateCall(fnEngineDestroy, {eng});
      b.CreateRet(cI32(2));
    }

    // Dispatch entry_name -> exported tsfg_hot_<name>
    b.SetInsertPoint(dispatchB);
    llvm::Value *gcBefore = b.CreateCall(fnGcAllocCount, {eng});
    llvm::Value *entryName = b.CreateLoad(ptrTy, entryNamePtr);
    auto *matchedB = llvm::BasicBlock::Create(ctx, "entry_matched", mainFn);
    for (const auto &[name, fn] : exportFns) {
      llvm::Value *eq = b.CreateICmpEQ(b.CreateCall(fnStrcmp, {entryName, strPtr(b, name)}), cI32(0));
      auto *hitB = llvm::BasicBlock::Create(ctx, "exp_hit", mainFn);
      auto *missB = llvm::BasicBlock::Create(ctx, "exp_miss", mainFn);
      b.CreateCondBr(eq, hitB, missB);
      b.SetInsertPoint(hitB);
      b.CreateStore(fn, entryFnPtr);
      b.CreateBr(matchedB);
      b.SetInsertPoint(missB);
    }
    b.CreateCall(fnFprintf,
                 {getStderrStream(b), strPtr(b, "tsfg-aot: exported function '%s' not found\n"), entryName});
    b.CreateCall(fnEngineDestroy, {eng});
    b.CreateRet(cI32(2));

    // Invoke entry function
    b.SetInsertPoint(matchedB);
    llvm::Value *fnPtr = b.CreateLoad(ptrTy, entryFnPtr);
    llvm::Value *finalArgc = b.CreateLoad(i32Ty, argCountPtr);
    b.CreateCall(hotFnTy, fnPtr, {eng, cNull(), callArgsArr, finalArgc, outValPtr});

    llvm::Value *gcAfter = b.CreateCall(fnGcAllocCount, {eng});
    llvm::Value *gcDelta =
        b.CreateSelect(b.CreateICmpUGE(gcAfter, gcBefore), b.CreateSub(gcAfter, gcBefore), cI64(0));
    llvm::Value *arenaUsed = b.CreateCall(fnArenaUsed, {eng});
    llvm::Value *arenaPeak = b.CreateCall(fnArenaPeak, {eng});
    llvm::Value *tr = b.CreateCall(fnGetTrap, {eng});
    llvm::Value *hasExc = b.CreateCall(fnHasExc, {eng});
    llvm::Value *remFuel = b.CreateCall(fnGetFuel, {eng});
    llvm::Value *fuelConsumed =
        b.CreateSelect(b.CreateICmpUGE(fuel, remFuel), b.CreateSub(fuel, remFuel), cI64(0));

    // Optional --bench-iters loop
    llvm::Value *benchIters = b.CreateLoad(i32Ty, benchItersPtr);
    llvm::Value *benchWarmup = b.CreateLoad(i32Ty, benchWarmupPtr);
    llvm::Value *doBench =
        b.CreateAnd(b.CreateAnd(b.CreateICmpEQ(tr, cI32(0)), b.CreateICmpEQ(hasExc, cI32(0))),
                    b.CreateICmpUGT(benchIters, cI32(0)));
    auto *benchB = llvm::BasicBlock::Create(ctx, "bench", mainFn);
    auto *reportB = llvm::BasicBlock::Create(ctx, "report", mainFn);
    b.CreateCondBr(doBench, benchB, reportB);

    b.SetInsertPoint(benchB);
    {
      llvm::Value *biPtr = createEntryAlloca(mainFn, i32Ty, "bi");
      b.CreateStore(cI32(0), biPtr);
      auto *wCond = llvm::BasicBlock::Create(ctx, "w_cond", mainFn);
      auto *wBody = llvm::BasicBlock::Create(ctx, "w_body", mainFn);
      auto *tStart = llvm::BasicBlock::Create(ctx, "t_start", mainFn);
      auto *tCond = llvm::BasicBlock::Create(ctx, "t_cond", mainFn);
      auto *tBody = llvm::BasicBlock::Create(ctx, "t_body", mainFn);
      auto *tEnd = llvm::BasicBlock::Create(ctx, "t_end", mainFn);
      b.CreateBr(wCond);

      b.SetInsertPoint(wCond);
      llvm::Value *w = b.CreateLoad(i32Ty, biPtr);
      b.CreateCondBr(b.CreateICmpULT(w, benchWarmup), wBody, tStart);
      b.SetInsertPoint(wBody);
      b.CreateCall(fnResetCall, {eng, fuel, cI32(64)});
      b.CreateCall(hotFnTy, fnPtr, {eng, cNull(), callArgsArr, finalArgc, benchOutPtr});
      b.CreateStore(b.CreateAdd(w, cI32(1)), biPtr);
      b.CreateBr(wCond);

      b.SetInsertPoint(tStart);
      llvm::Value *t0 = b.CreateCall(fnBenchNowNs, {});
      b.CreateStore(cI32(0), biPtr);
      b.CreateBr(tCond);

      b.SetInsertPoint(tCond);
      llvm::Value *it = b.CreateLoad(i32Ty, biPtr);
      b.CreateCondBr(b.CreateICmpULT(it, benchIters), tBody, tEnd);
      b.SetInsertPoint(tBody);
      b.CreateCall(fnResetCall, {eng, fuel, cI32(64)});
      b.CreateCall(hotFnTy, fnPtr, {eng, cNull(), callArgsArr, finalArgc, benchOutPtr});
      b.CreateStore(b.CreateAdd(it, cI32(1)), biPtr);
      b.CreateBr(tCond);

      b.SetInsertPoint(tEnd);
      llvm::Value *t1 = b.CreateCall(fnBenchNowNs, {});
      llvm::Value *elapsed = b.CreateSelect(b.CreateICmpUGE(t1, t0), b.CreateSub(t1, t0), cI64(0));
      b.CreateStore(elapsed, benchNsPtr);
      b.CreateBr(reportB);
    }

    // Report JSON result
    b.SetInsertPoint(reportB);
    auto *repTrapB = llvm::BasicBlock::Create(ctx, "rep_trap", mainFn);
    auto *repChkExcB = llvm::BasicBlock::Create(ctx, "rep_chk_exc", mainFn);
    auto *repExcB = llvm::BasicBlock::Create(ctx, "rep_exc", mainFn);
    auto *repOkB = llvm::BasicBlock::Create(ctx, "rep_ok", mainFn);
    auto *doneB = llvm::BasicBlock::Create(ctx, "done", mainFn);
    b.CreateCondBr(b.CreateICmpNE(tr, cI32(0)), repTrapB, repChkExcB);

    b.SetInsertPoint(repTrapB);
    {
      llvm::Value *tname = b.CreateCall(fnTrapCodeName, {tr});
      b.CreateCall(
          fnPrintf,
          {strPtr(b, "{\"status\":\"trap\",\"trap\":%d,\"code\":\"%s\",\"fuelConsumed\":%llu,\"gcAllocDelta\":%llu,\"arenaUsedBytes\":%llu,\"arenaPeakBytes\":%llu}\n"),
           tr, tname, fuelConsumed, gcDelta, arenaUsed, arenaPeak});
      b.CreateStore(cI32(2), exitCodePtr);
      b.CreateBr(doneB);
    }

    b.SetInsertPoint(repChkExcB);
    b.CreateCondBr(b.CreateICmpNE(hasExc, cI32(0)), repExcB, repOkB);

    b.SetInsertPoint(repExcB);
    {
      auto [exTag, exPay] = emitTakeExc(b, mainFn, eng);
      llvm::Value *exTag32 = b.CreateZExt(exTag, i32Ty);
      llvm::Value *exI32 =
          b.CreateSelect(b.CreateICmpEQ(exTag, cI16(9)), cI32(0), b.CreateTrunc(exPay, i32Ty));
      b.CreateCall(
          fnPrintf,
          {strPtr(b, "{\"status\":\"managed_exception\",\"code\":\"r01-e-uncaught\",\"tag\":%u,\"i32\":%d,\"fuelConsumed\":%llu,\"gcAllocDelta\":%llu,\"arenaUsedBytes\":%llu,\"arenaPeakBytes\":%llu}\n"),
           exTag32, exI32, fuelConsumed, gcDelta, arenaUsed, arenaPeak});
      b.CreateStore(cI32(2), exitCodePtr);
      b.CreateBr(doneB);
    }

    b.SetInsertPoint(repOkB);
    {
      llvm::Value *outTag = b.CreateLoad(i16Ty, b.CreateStructGEP(tsfgValTy, outValPtr, 0));
      llvm::Value *outPay = b.CreateLoad(i64Ty, b.CreateStructGEP(tsfgValTy, outValPtr, 3));
      llvm::Value *isStr = b.CreateICmpEQ(outTag, cI16(9));
      llvm::Value *spay = b.CreateSelect(isStr, cI64(0), outPay);
      llvm::Value *spay32 = b.CreateTrunc(spay, i32Ty);
      llvm::Value *boolStr = b.CreateSelect(b.CreateICmpNE(spay, cI64(0)), strPtr(b, "true"), strPtr(b, "false"));

      b.CreateCall(
          fnPrintf,
          {strPtr(b, "{\"status\":\"ok\",\"tag\":%u,\"i32\":%d,\"i64\":%lld,\"i64Str\":\"%lld\",\"u32\":%u,\"u64\":%llu,\"u64Str\":\"%llu\",\"f32Bits\":\"%08x\",\"f64Bits\":\"%016llx\",\"bool\":%s,\"fuelConsumed\":%llu,\"gcAllocDelta\":%llu,\"arenaUsedBytes\":%llu,\"arenaPeakBytes\":%llu"),
           b.CreateZExt(outTag, i32Ty), spay32, spay, spay, spay32, spay, spay, spay32, spay,
           boolStr, fuelConsumed, gcDelta, arenaUsed, arenaPeak});

      auto *prStrB = llvm::BasicBlock::Create(ctx, "pr_str", mainFn);
      auto *afterStrB = llvm::BasicBlock::Create(ctx, "after_str", mainFn);
      b.CreateCondBr(isStr, prStrB, afterStrB);
      b.SetInsertPoint(prStrB);
      b.CreateCall(fnPrintJsonString, {eng, b.CreateIntToPtr(outPay, ptrTy)});
      b.CreateBr(afterStrB);

      b.SetInsertPoint(afterStrB);
      auto *prBenchB = llvm::BasicBlock::Create(ctx, "pr_bench", mainFn);
      auto *afterBenchB = llvm::BasicBlock::Create(ctx, "after_bench", mainFn);
      b.CreateCondBr(b.CreateICmpUGT(benchIters, cI32(0)), prBenchB, afterBenchB);
      b.SetInsertPoint(prBenchB);
      b.CreateCall(fnPrintf,
                   {strPtr(b, ",\"benchIters\":%u,\"elapsedNs\":%llu"), benchIters,
                    b.CreateLoad(i64Ty, benchNsPtr)});
      b.CreateBr(afterBenchB);

      b.SetInsertPoint(afterBenchB);
      b.CreateCall(fnPrintf, {strPtr(b, "}\n")});
      b.CreateStore(cI32(0), exitCodePtr);
      b.CreateBr(doneB);
    }

    b.SetInsertPoint(doneB);
    b.CreateCall(fnEngineDestroy, {eng});
    b.CreateRet(b.CreateLoad(i32Ty, exitCodePtr));
  }
};

} // namespace

bool emitNativeAotEntryObj(const HirProgram &prog, const AotEntryEmitOptions &opts,
                           std::vector<uint8_t> &outObjBytes, std::string &errorOut) {
  if (opts.kind == AotEntryKind::HotHostDll) {
    return emitNativeHotHostShimObj(prog, opts, outObjBytes, errorOut);
  }
  if (opts.kind == AotEntryKind::SharedLib) {
    return emitNativeSharedLibShimObj(prog, opts, outObjBytes, errorOut);
  }

  ensureLlvmX86TargetsInitialized();
  const std::string normTriple = normalizeAotTargetTriple(opts.targetTriple);
  const bool isWasm32 = aot::isWasm32Triple(normTriple);
  const bool isAArch64 = aot::isAArch64Triple(normTriple);
  const bool isMachO = aot::isMachOTriple(normTriple);
  if (isWasm32) {
    ensureLlvmWebAssemblyTargetsInitialized();
  }
  if (isAArch64) {
    ensureLlvmAArch64TargetsInitialized();
  }

  llvm::LLVMContext llvmCtx;
  llvm::Module mod("tsfg-aot-entry", llvmCtx);
  llvm::Triple triple(normTriple);
  mod.setTargetTriple(triple);

  std::string targetErr;
  const auto *targetInfo = llvm::TargetRegistry::lookupTarget(triple, targetErr);
  if (!targetInfo) {
    errorOut = "[aot-entry-target] " + targetErr;
    return false;
  }

  llvm::TargetOptions tOpts;
  tOpts.AllowFPOpFusion = llvm::FPOpFusion::Strict;
  tOpts.NoInfsFPMath = false;
  tOpts.NoNaNsFPMath = false;
  tOpts.NoSignedZerosFPMath = false;

  const char *cpu =
      isWasm32 ? kEntryCpuWasm32 : (isAArch64 ? aot::kIsaCpuAArch64 : kEntryCpuBaseline);
  std::string featuresStr =
      isWasm32 ? std::string(kEntryFeaturesWasm32)
               : (isAArch64 ? std::string(aot::kIsaFeaturesAArch64) : std::string(kEntryFeaturesV2));
  if (isWasm32 && opts.wasmAtomics) {
    featuresStr += ",+atomics";
  }
  const char *features = featuresStr.c_str();
  auto cgOpt = (opts.optLevel >= 2) ? llvm::CodeGenOptLevel::Default : llvm::CodeGenOptLevel::None;
  std::unique_ptr<llvm::TargetMachine> tm(
      isWasm32
          ? targetInfo->createTargetMachine(triple, cpu, features, tOpts,
                                            opts.wasmPic ? llvm::Reloc::PIC_ : llvm::Reloc::Static,
                                            std::nullopt, cgOpt)
          : targetInfo->createTargetMachine(triple, cpu, features, tOpts,
                                            llvm::Reloc::PIC_, llvm::CodeModel::Small, cgOpt));
  if (!tm) {
    errorOut = "[aot-entry-tm] failed to create TargetMachine for " + normTriple;
    return false;
  }
  mod.setDataLayout(tm->createDataLayout());

  auto exports = collectEmittedExports(prog, opts.emitOnlyFnIds);
  if (isWasm32) {
    // Freestanding WebAssembly entry object: zero libc/WASI imports.
    auto *i32Ty = llvm::Type::getInt32Ty(llvmCtx);
    auto *ptrTy = llvm::PointerType::getUnqual(llvmCtx);
    auto *fnBootstrap = llvm::Function::Create(
        llvm::FunctionType::get(i32Ty, {ptrTy}, false), llvm::Function::ExternalLinkage, "tsfg_aot_bootstrap", &mod);
    auto *fnLoadModuleEx = llvm::Function::Create(
        llvm::FunctionType::get(ptrTy, {ptrTy, ptrTy, i32Ty, i32Ty}, false),
        llvm::Function::ExternalLinkage, "tsfg_engine_load_module_ex", &mod);

    auto *bootFn = llvm::Function::Create(
        llvm::FunctionType::get(i32Ty, {ptrTy}, false), llvm::Function::ExternalLinkage,
        "tsfg_wasm_entry_bootstrap", &mod);
    bootFn->setVisibility(llvm::GlobalValue::DefaultVisibility);
    llvm::IRBuilder<> b(llvm::BasicBlock::Create(llvmCtx, "entry", bootFn));
    llvm::Value *eng = bootFn->getArg(0);
    if (!opts.companionBytecode.empty()) {
      auto *bcData = llvm::ConstantDataArray::get(
          llvmCtx, llvm::ArrayRef<uint8_t>(opts.companionBytecode.data(), opts.companionBytecode.size()));
      auto *bcGv = new llvm::GlobalVariable(
          mod, bcData->getType(), /*isConstant=*/true, llvm::GlobalValue::InternalLinkage,
          bcData, "g_tsfg_companion_tbc");
      bcGv->setAlignment(llvm::Align(8));
      b.CreateCall(fnLoadModuleEx, {eng, bcGv,
                                    llvm::ConstantInt::get(i32Ty, opts.companionBytecode.size()),
                                    llvm::ConstantInt::get(i32Ty, static_cast<uint64_t>(1u << 30))});
    }
    b.CreateRet(b.CreateCall(fnBootstrap, {eng}));

    auto *cntFn = llvm::Function::Create(
        llvm::FunctionType::get(i32Ty, {}, false), llvm::Function::ExternalLinkage,
        "tsfg_wasm_export_count", &mod);
    cntFn->setVisibility(llvm::GlobalValue::DefaultVisibility);
    llvm::IRBuilder<> cb(llvm::BasicBlock::Create(llvmCtx, "entry", cntFn));
    cb.CreateRet(llvm::ConstantInt::get(i32Ty, exports.size()));
  } else {
    ExeEntryBuilder builder(llvmCtx, mod, triple.isOSWindows(), isMachO || triple.isOSDarwin());
    builder.declareExterns();
    builder.emitTrapCodeNameFn();
    builder.emitBenchNowNsFn();
    builder.emitParseArgTokenFn();
    builder.emitPrintJsonStringFn();
    builder.emitMainFn(opts.defaultEntry, exports, opts.companionBytecode);
  }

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
    errorOut = "[aot-entry-verify] LLVM IR verification failed: " + verifyMsg;
    return false;
  }

  llvm::SmallVector<char, 0> objBuf;
  llvm::raw_svector_ostream objStream(objBuf);
  llvm::legacy::PassManager codegenPasses;
  if (tm->addPassesToEmitFile(codegenPasses, objStream, nullptr, llvm::CodeGenFileType::ObjectFile)) {
    errorOut = "[aot-entry-obj] TargetMachine cannot emit ObjectFile for " + normTriple;
    return false;
  }
  codegenPasses.run(mod);
  outObjBytes.assign(reinterpret_cast<const uint8_t *>(objBuf.data()),
                     reinterpret_cast<const uint8_t *>(objBuf.data()) + objBuf.size());
  return true;
}

} // namespace tsfg::unified::cabi
