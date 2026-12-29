// SPDX-License-Identifier: MIT
#include "c-abi/core-ir-context.h"
#include "c-abi/aot-entry-emit.h"
#include "unified/aot/aot-loop-simd.h"
#include "unified/coro-liveness.h"
#include "unified/coro-lower.h"
#include "unified/coro-verify.h"
#include "unified/ecs-v3-lower.h"
#include "unified/ecs-v4-accumulate.h"
#include "unified/hir-opt-sroa.h"
#include "unified/p4-value-containers.h"
#include "unified/rollback-verify.h"
#include "unified/schema-codec-lower.h"
#include "unified/value-types-lower.h"
#include "unified-bytecode.h"
#include "unified-mlir-aot.h"
#include "unified-spirv.h"
#include "unified-verify.h"
#include "llvm/ADT/StringRef.h"
#include <set>
#include <sstream>

namespace {

std::string normalizeTriple(const char *raw) {
  return tsfg::unified::cabi::normalizeAotTargetTriple(raw ? llvm::StringRef(raw) : llvm::StringRef());
}

void parseEmitFilterDirectives(const char *raw,
                               std::vector<std::string> &emitOnlyOut,
                               std::vector<std::string> &vmPkgPrefixesOut,
                               std::set<std::string> &vmConcreteFnsOut,
                               std::string &gpuTargetsCsvOut) {
  if (!raw || raw[0] == '\0') return;
  llvm::StringRef rem(raw);
  while (!rem.empty()) {
    auto [head, tail] = rem.split(',');
    llvm::StringRef tok = head.trim();
    if (!tok.empty()) {
      if (tok.starts_with("@vm-pkg:")) {
        llvm::StringRef pfx = tok.drop_front(8).trim();
        if (!pfx.empty()) vmPkgPrefixesOut.push_back(pfx.str());
      } else if (tok.starts_with("@vm-fn:")) {
        llvm::StringRef entry = tok.drop_front(7).trim();
        if (!entry.empty()) vmConcreteFnsOut.insert(entry.str());
      } else if (tok.starts_with("@gpu-targets:")) {
        llvm::StringRef gt = tok.drop_front(13).trim();
        if (!gt.empty()) {
          if (!gpuTargetsCsvOut.empty()) gpuTargetsCsvOut.push_back(',');
          gpuTargetsCsvOut += gt.str();
        }
      } else {
        emitOnlyOut.push_back(tok.str());
      }
    }
    rem = tail;
  }
}

} // namespace

TsfgCoreIrContext::TsfgCoreIrContext() {
  tsfg::unified::cabi::ensureLlvmX86TargetsInitialized();
  tsfg::unified::cabi::ensureLlvmWebAssemblyTargetsInitialized();
  tsfg::unified::cabi::ensureLlvmAArch64TargetsInitialized();
  tsfg::unified::registerUnifiedMlirDialects(dialectRegistry);
  tsfg::unified::registerUnifiedSpirvDialects(dialectRegistry);
}

TsfgCoreIrContext::~TsfgCoreIrContext() = default;

mlir::MLIRContext &TsfgCoreIrContext::acquireMlirContextLocked() {
  if (!mlirCtx || mlirCompileCount >= kMaxMlirCompilesPerContext) {
    mlirCtx = std::make_unique<mlir::MLIRContext>(dialectRegistry);
    mlirCtx->disableMultithreading();
    tsfg::unified::loadUnifiedMlirDialects(*mlirCtx);
    tsfg::unified::loadUnifiedSpirvDialects(*mlirCtx);
    mlirCompileCount = 0;
  }
  ++mlirCompileCount;
  return *mlirCtx;
}

int32_t TsfgCoreIrContext::compileProgram(const tsfg::unified::HirProgram &prog,
                                          const TsfgCoreIrCompileOptions &opts,
                                          TsfgCoreIrResult &outRes) {
  using namespace tsfg::unified;

  if (opts.abi_version != TSFG_CORE_IR_ABI_VERSION) {
    outRes.errorUtf8 = "[tsfg-core-ir-abi] unsupported abi_version";
    return TSFG_CORE_IR_ERR_INVALID_ARG;
  }
  if (opts.bytecode_version != 0 && opts.bytecode_version != 2 && opts.bytecode_version != 3) {
    outRes.errorUtf8 = "[tsfg-core-ir-abi] bytecode_version must be 0, 2, or 3";
    return TSFG_CORE_IR_ERR_INVALID_ARG;
  }

  VerifiedEffects effects;
  std::vector<HirDiagnostic> verifyDiags;
  if (!verifyUnifiedHir(prog, effects, verifyDiags)) {
    std::string msg;
    for (const auto &d : verifyDiags) {
      if (!msg.empty()) msg.push_back('\n');
      msg += "[" + d.code + "] " + d.message;
      if (!d.span.file.empty()) {
        msg += " (" + d.span.file + ":" + std::to_string(d.span.startLine) + ":" +
               std::to_string(d.span.startCol) + ")";
      }
    }
    if (msg.empty()) msg = "[tsfg-unified-verify] HIR verification failed";
    outRes.errorUtf8 = std::move(msg);
    return TSFG_CORE_IR_ERR_VERIFY;
  }

  const uint32_t flags = opts.emit_flags;
  const bool wantBytecode = (flags & TSFG_EMIT_BYTECODE) != 0;
  const bool wantTmeta = (flags & TSFG_EMIT_TMETA) != 0;
  const bool wantAotObj = (flags & TSFG_EMIT_AOT_OBJ) != 0;
  const bool wantAotEntry = (flags & TSFG_EMIT_AOT_ENTRY_OBJ) != 0;
  const bool wantSpirv = (flags & TSFG_EMIT_SPIRV) != 0;
  AotProfile aotProfile = AotProfile::DevHotreload;
  bool useHotCalls = (flags & TSFG_EMIT_DIRECT_CALLS) == 0;
  int optLevel = (flags & TSFG_EMIT_RELEASE_O2) ? 2 : 0;
  if ((flags & TSFG_EMIT_PROFILE_EXPLICIT) != 0) {
    const uint32_t rawProfile = (flags & TSFG_EMIT_PROFILE_MASK) >> TSFG_EMIT_PROFILE_SHIFT;
    if (rawProfile == TSFG_AOT_PROFILE_DEV_HOTRELOAD) {
      aotProfile = AotProfile::DevHotreload;
      useHotCalls = (flags & TSFG_EMIT_DIRECT_CALLS) == 0;
      optLevel = (flags & TSFG_EMIT_RELEASE_O2) ? 2 : 0;
    } else if (rawProfile == TSFG_AOT_PROFILE_RELEASE_PATCHABLE) {
      aotProfile = AotProfile::ReleasePatchable;
      useHotCalls = false;
      optLevel = 2;
    } else if (rawProfile == TSFG_AOT_PROFILE_RELEASE_LTO) {
      aotProfile = AotProfile::ReleaseLto;
      useHotCalls = false;
      optLevel = 2;
    } else {
      outRes.errorUtf8 = "[tsfg-core-ir-abi] unsupported TsfgAotProfile value in emit_flags";
      return TSFG_CORE_IR_ERR_INVALID_ARG;
    }
  }
  const std::string targetTriple = normalizeTriple(opts.target_triple);
  const bool isWasm32 = aot::isWasm32Triple(targetTriple);
  const bool isAArch64 = aot::isAArch64Triple(targetTriple);
  const std::string targetIsa =
      isWasm32 ? "simd128"
               : (isAArch64 ? "arm64-neon"
                            : ((flags & TSFG_EMIT_ISA_AVX2) ? "avx2" : "x86-64-v2"));
  const bool wasmPic =
      ((flags & TSFG_EMIT_WASM_PIC) != 0) || (isWasm32 && ((flags & TSFG_EMIT_AOT_ENTRY_HOT) != 0));
  const bool wasmAtomics = (flags & TSFG_EMIT_WASM_ATOMICS) != 0;
  const bool isStaticModule = (flags & TSFG_EMIT_STATIC_MODULE) != 0;

  std::vector<std::string> emitOnly;
  std::vector<std::string> vmTierPrefixes;
  std::set<std::string> vmTierConcreteFns;
  std::string gpuTargetsCsv;
  parseEmitFilterDirectives(opts.emit_only_fn_ids, emitOnly, vmTierPrefixes, vmTierConcreteFns, gpuTargetsCsv);
  if (gpuTargetsCsv.empty()) gpuTargetsCsv = "spirv";

  // Run coroutine / ECS v3 / Wave 2 value-type & schema-codec passes on a mutable copy
  // (mirroring unified-pipeline.cpp), and run Tier-4 `HirValueSroaAndFlatArrayPass` only on non-P0/P1 modules.
  const bool allowClsInline = (!useHotCalls && optLevel >= 2);
  HirProgram optProg = cloneHirProgram(prog);
  auto joinDiags = [](const std::vector<HirDiagnostic> &ds, const char *fallback) -> std::string {
    std::string msg;
    for (const auto &d : ds) {
      if (!msg.empty()) msg.push_back('\n');
      msg += "[" + d.code + "] " + d.message;
      if (!d.span.file.empty()) {
        msg += " (" + d.span.file + ":" + std::to_string(d.span.startLine) + ":" +
               std::to_string(d.span.startCol) + ")";
      }
    }
    return msg.empty() ? std::string(fallback) : msg;
  };
  EcsV3ModuleInfo ecsV3Info;
  if (programHasEcsV3(optProg)) {
    std::vector<HirDiagnostic> ecsDiags;
    if (!verifyAndLowerEcsV3(optProg, effects, ecsV3Info, ecsDiags)) {
      outRes.errorUtf8 = joinDiags(ecsDiags, "[tsfg-ecs-v3] ECS v3 verification failed");
      return TSFG_CORE_IR_ERR_VERIFY;
    }
  }
  EcsV4AccumulateInfo ecsV4AccInfo;
  if (programHasEcsV4Accumulate(optProg)) {
    std::vector<HirDiagnostic> accDiags;
    if (!verifyAndLowerEcsV4Accumulate(optProg, ecsV4AccInfo, accDiags)) {
      outRes.errorUtf8 = joinDiags(accDiags, "[tsfg-ecs-v4] Accumulate<C> verification failed");
      return TSFG_CORE_IR_ERR_VERIFY;
    }
  }
  if (programHasRollbackSafe(optProg)) {
    std::vector<HirDiagnostic> rbDiags;
    if (!verifyRollbackSafety(optProg, effects, rbDiags)) {
      outRes.errorUtf8 = joinDiags(rbDiags, "[tsfg-rollback-verify] rollback safety verification failed");
      return TSFG_CORE_IR_ERR_VERIFY;
    }
  }
  if ((wantBytecode || wantTmeta || wantAotObj || wantAotEntry) &&
      programHasP4Ergonomics(optProg)) {
    std::vector<HirDiagnostic> p4Diags;
    if (!lowerP4ArenaFormatAndGuards(optProg, p4Diags)) {
      outRes.errorUtf8 = joinDiags(p4Diags, "[tsfg-p4-ergonomics] arena.format / guard lowering failed");
      return TSFG_CORE_IR_ERR_VERIFY;
    }
  }
  VersionedCodecSnapshot vcSnap;
  if ((wantBytecode || wantTmeta || wantAotObj || wantAotEntry) &&
      programHasVersionedCodec(optProg)) {
    captureVersionedCodecSnapshot(optProg, vcSnap);
  }
  bool usedDetMathFixedPrng = false;
  if ((wantBytecode || wantTmeta || wantAotObj || wantAotEntry) &&
      programHasDetMathFixedPrng(optProg)) {
    usedDetMathFixedPrng = true;
    std::vector<HirDiagnostic> dmDiags;
    if (!lowerDetMathFixedPrngInProgram(optProg, dmDiags)) {
      outRes.errorUtf8 = joinDiags(dmDiags, "[tsfg-det-math] deterministic math lowering failed");
      return TSFG_CORE_IR_ERR_EMIT;
    }
  }
  if ((wantBytecode || wantTmeta || wantAotObj || wantAotEntry) &&
      programHasP4Ergonomics(optProg)) {
    std::vector<HirDiagnostic> p4Diags;
    if (!lowerP4ValueContainers(optProg, p4Diags)) {
      outRes.errorUtf8 = joinDiags(p4Diags, "[tsfg-p4-containers] value container lowering failed");
      return TSFG_CORE_IR_ERR_VERIFY;
    }
  }
  // Verify coroutines BEFORE value-type lowering so Form B sees pure-value FixedArray/tagged unions;
  // lower coroutines AFTER value-type lowering so Form A frames trace lowered Array<T> backing slots.
  CoroModuleInfo coroInfo;
  const bool hasCoros = programHasCoroutines(optProg);
  if (hasCoros) {
    std::vector<HirDiagnostic> coroDiags;
    if (!verifyCoroutines(optProg, effects, coroDiags)) {
      outRes.errorUtf8 = joinDiags(coroDiags, "[tsfg-coro-verify] coroutine verification failed");
      return TSFG_CORE_IR_ERR_VERIFY;
    }
  }
  ValueTypesModuleInfo valueTypesInfo;
  bool usedSchemaCodec = false;
  if (programHasValueTypesP0B(optProg)) {
    std::vector<HirDiagnostic> vtDiags;
    if (!collectAndVerifyValueTypes(optProg, valueTypesInfo, vtDiags)) {
      outRes.errorUtf8 = joinDiags(vtDiags, "[tsfg-value-types] value type verification failed");
      return TSFG_CORE_IR_ERR_VERIFY;
    }
  }
  if (wantBytecode || wantTmeta || wantAotObj || wantAotEntry) {
    if (programHasSchemaCodecOrViews(optProg)) {
      usedSchemaCodec = true;
      std::vector<HirDiagnostic> scDiags;
      if (!verifyAndLowerSchemaCodecAndViews(optProg, valueTypesInfo, scDiags,
                                             vcSnap.captured ? &vcSnap : nullptr)) {
        outRes.errorUtf8 = joinDiags(scDiags, "[tsfg-schema-codec] schema codec lowering failed");
        return TSFG_CORE_IR_ERR_VERIFY;
      }
      if (!valueTypesInfo.empty() || programHasValueTypesP0B(optProg)) {
        std::vector<HirDiagnostic> vtRe;
        (void)collectAndVerifyValueTypes(optProg, valueTypesInfo, vtRe);
      }
    }
    if (!valueTypesInfo.empty()) {
      std::vector<HirDiagnostic> vtDiags;
      if (!lowerValueTypesInProgram(optProg, valueTypesInfo, vtDiags)) {
        outRes.errorUtf8 = joinDiags(vtDiags, "[tsfg-value-types] value type lowering failed");
        return TSFG_CORE_IR_ERR_EMIT;
      }
    }
    if (hasCoros) {
      std::string coroErr;
      if (!lowerCoroutinesInProgram(optProg, effects, coroInfo, coroErr)) {
        outRes.errorUtf8 = std::move(coroErr);
        return TSFG_CORE_IR_ERR_EMIT;
      }
    }
  }
  (void)usedSchemaCodec;
  (void)usedDetMathFixedPrng;
  if (wantBytecode || wantTmeta || wantAotObj || wantAotEntry) {
    computeAllFnSemanticHashes(optProg);
  }
  HirProgram gpuProg;
  if (wantSpirv) {
    gpuProg = cloneHirProgram(optProg);
  }
  if ((wantBytecode || wantTmeta || wantAotObj || wantAotEntry) && coroInfo.empty()) {
    HirSroaOptOptions sroaOpts;
    sroaOpts.allowClassMethodInlining = allowClsInline;
    sroaOpts.allowGlobalLoopHoisting = true;
    sroaOpts.allowSealedFieldFlattening = (optLevel >= 2 && emitOnly.empty());
    (void)runHirValueSroaAndFlatArrayPass(optProg, sroaOpts);
  }

  const bool hasVmTier = programHasVmTierFunctions(optProg, vmTierPrefixes, vmTierConcreteFns);
  const bool needCompanionBytecode = (wantAotEntry || isStaticModule) && emitOnly.empty() && hasVmTier;
  std::vector<uint8_t> companionBc;

  if (wantBytecode || wantTmeta || needCompanionBytecode) {
    BytecodeEmitOptions bcOpts;
    bcOpts.wireVersion = (opts.bytecode_version == 2) ? 2u : 3u;
    bcOpts.codeVersion = (opts.code_version == 0) ? 1ULL : static_cast<uint64_t>(opts.code_version);
    bcOpts.useHotCalls = useHotCalls;
    bcOpts.coroInfo = coroInfo.empty() ? nullptr : &coroInfo;
    bcOpts.ecsV3Info = ecsV3Info.empty() ? nullptr : &ecsV3Info;
    bcOpts.ecsV4AccInfo = ecsV4AccInfo.empty() ? nullptr : &ecsV4AccInfo;
    bcOpts.valueTypesInfo = valueTypesInfo.empty() ? nullptr : &valueTypesInfo;
    if (opts.module_id && opts.module_id[0] != '\0') {
      bcOpts.moduleIdOverride = opts.module_id;
    }
    BytecodeEmitResult bcRes;
    std::string bcErr;
    if (!emitUnifiedBytecode(optProg, effects, bcOpts, bcRes, bcErr)) {
      outRes.errorUtf8 = std::move(bcErr);
      return TSFG_CORE_IR_ERR_EMIT;
    }
    if (needCompanionBytecode) {
      companionBc = bcRes.bytes;
    }
    if (wantBytecode) {
      outRes.bytecode = std::move(bcRes.bytes);
    }
    if (wantTmeta) {
      std::string text = canonicalJson(bcRes.tmetaJson) + "\n";
      outRes.tmeta.assign(reinterpret_cast<const uint8_t *>(text.data()),
                          reinterpret_cast<const uint8_t *>(text.data()) + text.size());
    }
  }

  if (wantAotObj || wantSpirv) {
    std::lock_guard<std::mutex> lock(mu);
    mlir::MLIRContext &mctx = acquireMlirContextLocked();

    if (wantAotObj) {
      AotEmitOptions aotOpts;
      aotOpts.emitKind = AotEmitKind::Object;
      aotOpts.runtimeAbi = RuntimeAbi::TsfgRt;
      aotOpts.aotProfile = aotProfile;
      aotOpts.targetTriple = targetTriple;
      aotOpts.targetIsa = targetIsa;
      aotOpts.optLevel = optLevel;
      aotOpts.useHotCalls = useHotCalls;
      aotOpts.isHotHostModule = ((flags & TSFG_EMIT_AOT_ENTRY_HOT) != 0);
      aotOpts.wasmPic = wasmPic;
      aotOpts.wasmAtomics = wasmAtomics;
      if (isStaticModule) {
        std::string rawSlug;
        if (opts.entry_export_name && opts.entry_export_name[0] != '\0') {
          rawSlug = opts.entry_export_name;
        } else if (opts.module_id && opts.module_id[0] != '\0') {
          rawSlug = opts.module_id;
        } else {
          rawSlug = "module";
        }
        aotOpts.staticModuleSlug = sanitizeStaticModuleSlug(rawSlug);
        aotOpts.staticModulePrefix = "tsfg_static_module_" + aotOpts.staticModuleSlug + "_";
        if (!companionBc.empty()) {
          aotOpts.companionBytecode = std::move(companionBc);
        }
      }
      aotOpts.emitOnlyFnIds = emitOnly;
      aotOpts.vmTierPackagePrefixes = vmTierPrefixes;
      aotOpts.vmTierConcreteFns = vmTierConcreteFns;
      aotOpts.coroInfo = coroInfo.empty() ? nullptr : &coroInfo;

      AotEmitResult aotRes;
      std::string aotErr;
      if (!emitUnifiedMlirOrAotWithContext(optProg, effects, aotOpts, mctx, aotRes, aotErr)) {
        outRes.errorUtf8 = std::move(aotErr);
        return TSFG_CORE_IR_ERR_EMIT;
      }
      outRes.aotObj = std::move(aotRes.objBytes);
      std::string metaText = canonicalJson(aotRes.metadata) + "\n";
      outRes.aotMeta.assign(reinterpret_cast<const uint8_t *>(metaText.data()),
                            reinterpret_cast<const uint8_t *>(metaText.data()) + metaText.size());
    }

    if (wantSpirv) {
      llvm::StringRef kernelName;
      if (!wantAotEntry && opts.entry_export_name && opts.entry_export_name[0] != '\0') {
        kernelName = opts.entry_export_name;
      }
      GpuTargetSelection gpuSel;
      std::string tgtErr;
      if (!parseGpuTargetsCsv(gpuTargetsCsv, gpuSel, tgtErr)) {
        outRes.errorUtf8 = std::move(tgtErr);
        return TSFG_CORE_IR_ERR_INVALID_ARG;
      }
      SpirvEmitResult spvRes;
      std::string spvErr;
      if (!emitUnifiedGpuTargetsWithContext(gpuProg, kernelName, gpuSel, mctx, spvRes, spvErr)) {
        outRes.errorUtf8 = std::move(spvErr);
        return TSFG_CORE_IR_ERR_EMIT;
      }
      outRes.spirv.clear();
      outRes.spirv.reserve(spvRes.words.size() * 4);
      for (uint32_t w : spvRes.words) {
        outRes.spirv.push_back(static_cast<uint8_t>(w & 0xFFu));
        outRes.spirv.push_back(static_cast<uint8_t>((w >> 8) & 0xFFu));
        outRes.spirv.push_back(static_cast<uint8_t>((w >> 16) & 0xFFu));
        outRes.spirv.push_back(static_cast<uint8_t>((w >> 24) & 0xFFu));
      }
    }
  }

  if (wantAotEntry) {
    cabi::AotEntryEmitOptions entryOpts;
    if ((flags & TSFG_EMIT_AOT_ENTRY_HOT) != 0) {
      entryOpts.kind = cabi::AotEntryKind::HotHostDll;
    } else if ((flags & TSFG_EMIT_AOT_ENTRY_DLL) != 0) {
      entryOpts.kind = cabi::AotEntryKind::SharedLib;
    } else {
      entryOpts.kind = cabi::AotEntryKind::ExeMain;
    }
    entryOpts.targetTriple = targetTriple;
    entryOpts.optLevel = optLevel;
    entryOpts.defaultEntry =
        (opts.entry_export_name && opts.entry_export_name[0] != '\0') ? opts.entry_export_name : "main";
    entryOpts.wasmPic = wasmPic;
    entryOpts.wasmAtomics = wasmAtomics;
    entryOpts.emitOnlyFnIds = emitOnly;
    entryOpts.companionBytecode = std::move(companionBc);

    std::string entryErr;
    if (!cabi::emitNativeAotEntryObj(optProg, entryOpts, outRes.aotEntryObj, entryErr)) {
      outRes.errorUtf8 = std::move(entryErr);
      return TSFG_CORE_IR_ERR_EMIT;
    }
  }

  return TSFG_CORE_IR_OK;
}
