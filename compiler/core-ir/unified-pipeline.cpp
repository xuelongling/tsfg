// SPDX-License-Identifier: MIT
#include "unified-pipeline.h"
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
#include "unified-hir.h"
#include "unified-mlir-aot.h"
#include "unified-spirv.h"
#include "unified-verify.h"
#include "unified/binhir/binhir-decode.h"
#include "llvm/Support/JSON.h"
#include "llvm/Support/Program.h"
#include "llvm/Support/raw_ostream.h"
#include <cstdint>
#include <fstream>
#include <iostream>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

namespace {

constexpr size_t kMaxUnifiedInputBytes = 128 * 1024 * 1024;

bool readAllStdin(std::string &out, std::string &errOut) {
  if (llvm::sys::ChangeStdinToBinary()) {
    errOut = "[tsfg-unified-io] cannot switch stdin to binary mode";
    return false;
  }
  out.clear();
  char buf[8192];
  while (true) {
    std::cin.read(buf, sizeof(buf));
    std::streamsize n = std::cin.gcount();
    if (n < 0) {
      errOut = "[tsfg-unified-io] failed reading stdin";
      return false;
    }
    if (out.size() + static_cast<size_t>(n) > kMaxUnifiedInputBytes) {
      errOut = "[tsfg-unified-io] stdin input exceeds 128MiB limit";
      return false;
    }
    out.append(buf, static_cast<size_t>(n));
    if (std::cin.eof()) break;
    if (!std::cin) {
      errOut = "[tsfg-unified-io] stream error while reading stdin";
      return false;
    }
  }
  return true;
}

bool writeBinaryOutput(llvm::StringRef outPath, const void *data, size_t len, std::string &errOut) {
  if (!outPath.empty()) {
    std::ofstream f(outPath.str(), std::ios::binary | std::ios::trunc);
    if (!f) {
      errOut = "[tsfg-unified-io] cannot open output file: " + outPath.str();
      return false;
    }
    f.write(static_cast<const char *>(data), static_cast<std::streamsize>(len));
    if (!f) {
      errOut = "[tsfg-unified-io] failed writing output file: " + outPath.str();
      return false;
    }
    return true;
  }
  if (llvm::sys::ChangeStdoutToBinary()) {
    errOut = "[tsfg-unified-io] cannot switch stdout to binary mode";
    return false;
  }
  llvm::outs().write(static_cast<const char *>(data), len);
  llvm::outs().flush();
  if (llvm::outs().has_error()) {
    llvm::outs().clear_error();
    errOut = "[tsfg-unified-io] stdout write error";
    return false;
  }
  return true;
}

bool writeTextOutput(llvm::StringRef outPath, llvm::StringRef text, std::string &errOut) {
  return writeBinaryOutput(outPath, text.data(), text.size(), errOut);
}

bool writeSidecarJson(llvm::StringRef metaPath, const llvm::json::Value &val, std::string &errOut) {
  if (metaPath.empty()) return true;
  std::string text = canonicalJson(val) + "\n";
  return writeBinaryOutput(metaPath, text.data(), text.size(), errOut);
}

std::string normalizeTargetTripleArg(llvm::StringRef arg) {
  return cabi::normalizeAotTargetTriple(arg);
}

bool appendEmitOnlyTokens(llvm::StringRef raw,
                          std::vector<std::string> &out,
                          std::vector<std::string> &vmPkgPrefixes,
                          std::set<std::string> &vmConcreteFns) {
  bool added = false;
  while (!raw.empty()) {
    auto [head, tail] = raw.split(',');
    llvm::StringRef tok = head.trim();
    if (!tok.empty()) {
      if (tok.starts_with("@vm-pkg:")) {
        llvm::StringRef pfx = tok.drop_front(8).trim();
        if (!pfx.empty()) {
          vmPkgPrefixes.push_back(pfx.str());
          added = true;
        }
      } else if (tok.starts_with("@vm-fn:")) {
        llvm::StringRef entry = tok.drop_front(7).trim();
        if (!entry.empty()) {
          vmConcreteFns.insert(entry.str());
          added = true;
        }
      } else {
        out.push_back(tok.str());
        added = true;
      }
    }
    raw = tail;
  }
  return added;
}

} // namespace

int runUnifiedPipelineCommand(int argc, char **argv) {
  std::string emitMode = "bytecode";
  std::string hirFormat = "auto";
  std::string entryName = "main";
  std::string entryKind = "exe";
  std::string targetTriple = "x86_64-pc-windows-msvc";
  std::string targetIsa = "x86-64-v2";
  bool isaExplicit = false;
  std::string runtimeAbiStr = "tsfg_rt";
  std::string outPath;
  std::string outMetaPath;
  std::string emitOptGoalsPath;
  std::string kernelName;
  std::string gpuTargetsCsv = "spirv";
  std::string moduleIdOverride;
  std::string abiHashOverride;
  std::string staticSchemaHashOverride;
  std::vector<std::string> emitOnlyFnIds;
  std::vector<std::string> vmTierPackagePrefixes;
  std::set<std::string> vmTierConcreteFns;
  int optLevel = 2;
  bool optExplicit = false;
  uint32_t bytecodeVersion = 3;
  uint64_t codeVersion = 1;
  bool useHotCalls = true;
  bool callModeExplicit = false;
  AotProfile aotProfile = AotProfile::DevHotreload;
  bool spirvJson = false;
  bool wasmPic = false;
  bool wasmAtomics = false;
  std::string staticModuleSlugRaw;

  auto applyProfileArg = [&](llvm::StringRef v) -> bool {
    if (v == "dev-hotreload" || v == "debug" || v == "dev") {
      aotProfile = AotProfile::DevHotreload;
      if (!callModeExplicit) useHotCalls = true;
      if (!optExplicit) optLevel = 0;
      return true;
    }
    if (v == "release-patchable" || v == "release") {
      aotProfile = AotProfile::ReleasePatchable;
      if (!callModeExplicit) useHotCalls = false;
      if (!optExplicit) optLevel = 2;
      return true;
    }
    if (v == "release-lto" || v == "lto") {
      aotProfile = AotProfile::ReleaseLto;
      if (!callModeExplicit) useHotCalls = false;
      if (!optExplicit) optLevel = 2;
      return true;
    }
    return false;
  };

  for (int i = 2; i < argc; ++i) {
    llvm::StringRef arg(argv[i]);
    if (arg.starts_with("--emit=")) {
      emitMode = arg.drop_front(7).str();
    } else if (arg == "--emit" && i + 1 < argc) {
      emitMode = argv[++i];
    } else if (arg.starts_with("--profile=")) {
      llvm::StringRef v = arg.drop_front(10);
      if (!applyProfileArg(v)) {
        llvm::errs() << "[tsfg-unified-cli] unsupported --profile value: " << v
                     << " (expected dev-hotreload|release-patchable|release-lto|debug|release)\n";
        return 2;
      }
    } else if (arg == "--profile" && i + 1 < argc) {
      llvm::StringRef v(argv[++i]);
      if (!applyProfileArg(v)) {
        llvm::errs() << "[tsfg-unified-cli] unsupported --profile value: " << v
                     << " (expected dev-hotreload|release-patchable|release-lto|debug|release)\n";
        return 2;
      }
    } else if (arg.starts_with("--aot-profile=")) {
      llvm::StringRef v = arg.drop_front(14);
      if (!applyProfileArg(v)) {
        llvm::errs() << "[tsfg-unified-cli] unsupported --aot-profile value: " << v
                     << " (expected dev-hotreload|release-patchable|release-lto|debug|release)\n";
        return 2;
      }
    } else if (arg == "--aot-profile" && i + 1 < argc) {
      llvm::StringRef v(argv[++i]);
      if (!applyProfileArg(v)) {
        llvm::errs() << "[tsfg-unified-cli] unsupported --aot-profile value: " << v
                     << " (expected dev-hotreload|release-patchable|release-lto|debug|release)\n";
        return 2;
      }
    } else if (arg.starts_with("--opt=")) {
      llvm::StringRef v = arg.drop_front(6);
      if (v == "O0" || v == "0" || v == "debug") { optLevel = 0; optExplicit = true; }
      else if (v == "O2" || v == "2" || v == "release") { optLevel = 2; optExplicit = true; }
      else {
        llvm::errs() << "[tsfg-unified-cli] unsupported --opt value: " << v << '\n';
        return 2;
      }
    } else if (arg == "-O0") {
      optLevel = 0;
      optExplicit = true;
    } else if (arg == "-O2") {
      optLevel = 2;
      optExplicit = true;
    } else if (arg.starts_with("--target=")) {
      targetTriple = normalizeTargetTripleArg(arg.drop_front(9));
    } else if (arg == "--target" && i + 1 < argc) {
      targetTriple = normalizeTargetTripleArg(argv[++i]);
    } else if (arg.starts_with("--isa=")) {
      llvm::StringRef v = arg.drop_front(6);
      if (v == "x86-64-v2" || v == "v2" || v == "baseline") { targetIsa = "x86-64-v2"; isaExplicit = true; }
      else if (v == "avx2") { targetIsa = "avx2"; isaExplicit = true; }
      else if (v == "simd128" || v == "wasm-simd128" || v == "baseline-only") { targetIsa = "simd128"; isaExplicit = true; }
      else if (v == "neon" || v == "arm64-neon") { targetIsa = "arm64-neon"; isaExplicit = true; }
      else {
        llvm::errs() << "[tsfg-unified-cli] unsupported --isa value: " << v
                     << " (expected x86-64-v2|avx2|simd128|neon|arm64-neon|baseline-only)\n";
        return 2;
      }
    } else if (arg == "--isa" && i + 1 < argc) {
      llvm::StringRef v(argv[++i]);
      if (v == "x86-64-v2" || v == "v2" || v == "baseline") { targetIsa = "x86-64-v2"; isaExplicit = true; }
      else if (v == "avx2") { targetIsa = "avx2"; isaExplicit = true; }
      else if (v == "simd128" || v == "wasm-simd128" || v == "baseline-only") { targetIsa = "simd128"; isaExplicit = true; }
      else if (v == "neon" || v == "arm64-neon") { targetIsa = "arm64-neon"; isaExplicit = true; }
      else {
        llvm::errs() << "[tsfg-unified-cli] unsupported --isa value: " << v
                     << " (expected x86-64-v2|avx2|simd128|neon|arm64-neon|baseline-only)\n";
        return 2;
      }
    } else if (arg.starts_with("--runtime-abi=")) {
      runtimeAbiStr = arg.drop_front(14).str();
    } else if (arg.starts_with("--bytecode-version=")) {
      unsigned bv = 3;
      if (arg.drop_front(19).getAsInteger(10, bv) || (bv != 2 && bv != 3)) {
        llvm::errs() << "[tsfg-unified-cli] --bytecode-version must be 2 or 3\n";
        return 2;
      }
      bytecodeVersion = bv;
    } else if (arg == "--direct-calls") {
      useHotCalls = false;
      callModeExplicit = true;
    } else if (arg == "--hot-calls") {
      useHotCalls = true;
      callModeExplicit = true;
    } else if (arg.starts_with("--kernel=")) {
      kernelName = arg.drop_front(9).str();
    } else if (arg.starts_with("--gpu-targets=")) {
      gpuTargetsCsv = arg.drop_front(14).str();
    } else if (arg == "--gpu-targets" && i + 1 < argc) {
      gpuTargetsCsv = argv[++i];
    } else if (arg.starts_with("--out=")) {
      outPath = arg.drop_front(6).str();
    } else if (arg == "--out" && i + 1 < argc) {
      outPath = argv[++i];
    } else if (arg.starts_with("--out-meta=")) {
      outMetaPath = arg.drop_front(11).str();
    } else if (arg == "--out-meta" && i + 1 < argc) {
      outMetaPath = argv[++i];
    } else if (arg.starts_with("--emit-opt-goals=")) {
      emitOptGoalsPath = arg.drop_front(17).str();
    } else if (arg == "--emit-opt-goals" && i + 1 < argc) {
      emitOptGoalsPath = argv[++i];
    } else if (arg.starts_with("--code-version=")) {
      uint64_t cv = 1;
      if (!arg.drop_front(15).getAsInteger(10, cv)) codeVersion = cv;
    } else if (arg.starts_with("--module-id=")) {
      moduleIdOverride = arg.drop_front(12).str();
    } else if (arg.starts_with("--abi-hash=")) {
      abiHashOverride = arg.drop_front(11).str();
    } else if (arg.starts_with("--static-schema-hash=")) {
      staticSchemaHashOverride = arg.drop_front(21).str();
    } else if (arg.starts_with("--emit-only-fn-ids=")) {
      if (!appendEmitOnlyTokens(arg.drop_front(19), emitOnlyFnIds, vmTierPackagePrefixes, vmTierConcreteFns)) {
        llvm::errs() << "[tsfg-unified-cli] --emit-only-fn-ids requires at least one function id or name\n";
        return 2;
      }
    } else if (arg == "--emit-only-fn-ids" && i + 1 < argc) {
      if (!appendEmitOnlyTokens(argv[++i], emitOnlyFnIds, vmTierPackagePrefixes, vmTierConcreteFns)) {
        llvm::errs() << "[tsfg-unified-cli] --emit-only-fn-ids requires at least one function id or name\n";
        return 2;
      }
    } else if (arg.starts_with("--vm-tier-packages=")) {
      llvm::StringRef rem = arg.drop_front(19);
      while (!rem.empty()) {
        auto [head, tail] = rem.split(',');
        llvm::StringRef tok = head.trim();
        if (!tok.empty()) vmTierPackagePrefixes.push_back(tok.str());
        rem = tail;
      }
    } else if (arg == "--vm-tier-packages" && i + 1 < argc) {
      llvm::StringRef rem(argv[++i]);
      while (!rem.empty()) {
        auto [head, tail] = rem.split(',');
        llvm::StringRef tok = head.trim();
        if (!tok.empty()) vmTierPackagePrefixes.push_back(tok.str());
        rem = tail;
      }
    } else if (arg == "--spirv-json") {
      spirvJson = true;
    } else if (arg.starts_with("--hir-format=")) {
      hirFormat = arg.drop_front(13).str();
      if (hirFormat != "auto" && hirFormat != "json" && hirFormat != "bin") {
        llvm::errs() << "[tsfg-unified-cli] unsupported --hir-format value: " << hirFormat
                     << " (expected auto|json|bin)\n";
        return 2;
      }
    } else if (arg == "--hir-format" && i + 1 < argc) {
      hirFormat = argv[++i];
      if (hirFormat != "auto" && hirFormat != "json" && hirFormat != "bin") {
        llvm::errs() << "[tsfg-unified-cli] unsupported --hir-format value: " << hirFormat
                     << " (expected auto|json|bin)\n";
        return 2;
      }
    } else if (arg.starts_with("--entry=")) {
      entryName = arg.drop_front(8).str();
    } else if (arg == "--entry" && i + 1 < argc) {
      entryName = argv[++i];
    } else if (arg.starts_with("--entry-kind=")) {
      entryKind = arg.drop_front(13).str();
      if (entryKind != "exe" && entryKind != "hot" && entryKind != "dll") {
        llvm::errs() << "[tsfg-unified-cli] unsupported --entry-kind value: " << entryKind
                     << " (expected exe|hot|dll)\n";
        return 2;
      }
    } else if (arg == "--pic") {
      wasmPic = true;
    } else if (arg == "--wasm-atomics") {
      wasmAtomics = true;
    } else if (arg.starts_with("--static-module=")) {
      staticModuleSlugRaw = arg.drop_front(16).str();
    } else if (arg == "--static-module" && i + 1 < argc) {
      staticModuleSlugRaw = argv[++i];
    } else {
      llvm::errs() << "[tsfg-unified-cli] unknown option: " << arg << '\n';
      return 2;
    }
  }

  if (!isaExplicit) {
    if (aot::isWasm32Triple(targetTriple)) {
      targetIsa = "simd128";
    } else if (aot::isAArch64Triple(targetTriple)) {
      targetIsa = "arm64-neon";
    }
  }

  if (emitMode == "aot-obj") emitMode = "obj";
  if (emitMode != "bytecode" && emitMode != "mlir" && emitMode != "llvm-ir" &&
      emitMode != "obj" && emitMode != "aot-entry-obj" && emitMode != "spirv" &&
      emitMode != "abi") {
    llvm::errs() << "[tsfg-unified-cli] unsupported --emit mode '" << emitMode
                 << "' (expected bytecode|mlir|llvm-ir|obj|aot-obj|aot-entry-obj|spirv|abi)\n";
    return 2;
  }

  std::string stdinBytes;
  std::string ioErr;
  if (!readAllStdin(stdinBytes, ioErr)) {
    llvm::errs() << ioErr << '\n';
    return 2;
  }

  // Fast path: standalone R04 ABI spec layout request on `--emit=abi`!
  if (emitMode == "abi" && hirFormat != "bin" && !binhir::isBinaryHirMagic(stdinBytes)) {
    llvm::StringRef trimmed(stdinBytes);
    if (trimmed.size() >= 3 && static_cast<uint8_t>(trimmed[0]) == 0xEF &&
        static_cast<uint8_t>(trimmed[1]) == 0xBB && static_cast<uint8_t>(trimmed[2]) == 0xBF) {
      trimmed = trimmed.drop_front(3);
    }
    auto parsed = llvm::json::parse(trimmed);
    if (parsed) {
      if (const auto *obj = parsed->getAsObject()) {
        bool isSpecReq = (obj->getString("kind") == "tsfg.abi-layout-request");
        if (!isSpecReq && !obj->getString("schemaVersion") && !obj->get("program") &&
            !obj->get("functions") && obj->getArray("types")) {
          isSpecReq = true;
        }
        if (isSpecReq) {
          llvm::json::Value abiOut = nullptr;
          std::string abiErr;
          if (!computeAbiSpecJson(*obj, abiOut, abiErr)) {
            llvm::errs() << abiErr << '\n';
            return 3;
          }
          std::string text = canonicalJson(abiOut) + "\n";
          if (!writeTextOutput(outPath, text, ioErr)) {
            llvm::errs() << ioErr << '\n';
            return 2;
          }
          return 0;
        }
      }
    }
  }

  // 1. Parse `TSFGHIR2` binary or `tsfg.hir.v1` JSON (auto-detected by magic unless forced).
  HirProgram prog;
  std::string parseErr;
  const bool useBinHir =
      (hirFormat == "bin") || (hirFormat == "auto" && binhir::isBinaryHirMagic(stdinBytes));
  if (useBinHir) {
    if (!binhir::decodeHirProgramBin(stdinBytes, prog, parseErr)) {
      llvm::errs() << parseErr << '\n';
      return 3;
    }
  } else {
    if (!parseHirProgramJson(stdinBytes, prog, parseErr)) {
      llvm::errs() << parseErr << '\n';
      return 3;
    }
  }

  // 2. Interprocedural borrow/escape/stability, effect, and @abi verification!
  VerifiedEffects effects;
  std::vector<HirDiagnostic> verifyDiags;
  if (!verifyUnifiedHir(prog, effects, verifyDiags)) {
    for (const auto &d : verifyDiags) {
      llvm::errs() << "[" << d.code << "] " << d.message;
      if (!d.span.file.empty()) {
        llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
      }
      llvm::errs() << '\n';
    }
    return 3;
  }

  // 2a-pre. ECS v3 metadata validation & @stage topological sorting (`r10-system-cycle`).
  EcsV3ModuleInfo ecsV3Info;
  if (programHasEcsV3(prog)) {
    if (!verifyAndLowerEcsV3(prog, effects, ecsV3Info, verifyDiags)) {
      for (const auto &d : verifyDiags) {
        llvm::errs() << "[" << d.code << "] " << d.message;
        if (!d.span.file.empty()) {
          llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
        }
        llvm::errs() << '\n';
      }
      return 3;
    }
  }

  // 2a-ecs-v4. Wave P4-4 `Accumulate<C>` verification, canonical `.tmeta 1.6.0` extraction, and lowering.
  EcsV4AccumulateInfo ecsV4AccInfo;
  if (programHasEcsV4Accumulate(prog)) {
    if (!verifyAndLowerEcsV4Accumulate(prog, ecsV4AccInfo, verifyDiags)) {
      for (const auto &d : verifyDiags) {
        llvm::errs() << "[" << d.code << "] " << d.message;
        if (!d.span.file.empty()) {
          llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
        }
        llvm::errs() << '\n';
      }
      return 3;
    }
  }

  // 2a-rollback. Transitive `r10-rollback-global-mutation` check on `@rollback_safe` functions/systems.
  if (programHasRollbackSafe(prog)) {
    if (!verifyRollbackSafety(prog, effects, verifyDiags)) {
      for (const auto &d : verifyDiags) {
        llvm::errs() << "[" << d.code << "] " << d.message;
        if (!d.span.file.empty()) {
          llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
        }
        llvm::errs() << '\n';
      }
      return 3;
    }
  }

  // 2a-p4-pre. Wave P4-2 `arena.format(fmt, ...args) -> StringView` & `using` guards
  // (runs before fixed-point normalization so `fx32`/`fx64` formatting preserves exact tag).
  if (emitMode != "abi" && emitMode != "spirv" && programHasP4Ergonomics(prog)) {
    if (!lowerP4ArenaFormatAndGuards(prog, verifyDiags)) {
      for (const auto &d : verifyDiags) {
        llvm::errs() << "[" << d.code << "] " << d.message;
        if (!d.span.file.empty()) {
          llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
        }
        llvm::errs() << '\n';
      }
      return 3;
    }
  }

  // 2a-math. Lower deterministic math, fixed-point (`fx32`/`fx64`/`Vec2fx`/`Vec3fx`), and PRNG builtins.
  VersionedCodecSnapshot vcSnap;
  if (emitMode != "abi" && emitMode != "spirv" && programHasVersionedCodec(prog)) {
    captureVersionedCodecSnapshot(prog, vcSnap);
  }
  bool usedDetMathFixedPrng = false;
  if (emitMode != "abi" && emitMode != "spirv" && programHasDetMathFixedPrng(prog)) {
    usedDetMathFixedPrng = true;
    if (!lowerDetMathFixedPrngInProgram(prog, verifyDiags)) {
      for (const auto &d : verifyDiags) {
        llvm::errs() << "[" << d.code << "] " << d.message;
        if (!d.span.file.empty()) {
          llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
        }
        llvm::errs() << '\n';
      }
      return 3;
    }
  }

  // 2a-p4-containers. Wave P4-2 zero-GC value-plane containers (`SmallVec`, `FixedMap`, `FixedSet`, `BitSet`).
  if (emitMode != "abi" && emitMode != "spirv" && programHasP4Ergonomics(prog)) {
    if (!lowerP4ValueContainers(prog, verifyDiags)) {
      for (const auto &d : verifyDiags) {
        llvm::errs() << "[" << d.code << "] " << d.message;
        if (!d.span.file.empty()) {
          llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
        }
        llvm::errs() << '\n';
      }
      return 3;
    }
  }

  // 2a. Stackless coroutine verification (BEFORE value-type lowering so Form B sees
  //     pure-value FixedArray / tagged unions). Lowering runs AFTER value-type lowering
  //     so Form A frames classify lowered Array<T> backing slots as GC RefSlots.
  CoroModuleInfo coroInfo;
  const bool hasCoros = programHasCoroutines(prog);
  if (hasCoros) {
    if (!verifyCoroutines(prog, effects, verifyDiags)) {
      for (const auto &d : verifyDiags) {
        llvm::errs() << "[" << d.code << "] " << d.message;
        if (!d.span.file.empty()) {
          llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
        }
        llvm::errs() << '\n';
      }
      return 3;
    }
  }

  // 2a-post. Wave 2 Value-Plane Closure (`FixedArray<T,N>`, `@value` tagged unions) & SchemaCodec/TypedViews.
  ValueTypesModuleInfo valueTypesInfo;
  bool usedSchemaCodec = false;
  if (programHasValueTypesP0B(prog)) {
    if (!collectAndVerifyValueTypes(prog, valueTypesInfo, verifyDiags)) {
      for (const auto &d : verifyDiags) {
        llvm::errs() << "[" << d.code << "] " << d.message;
        if (!d.span.file.empty()) {
          llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
        }
        llvm::errs() << '\n';
      }
      return 3;
    }
  }
  if (emitMode != "abi" && emitMode != "spirv") {
    if (programHasSchemaCodecOrViews(prog)) {
      usedSchemaCodec = true;
      if (!verifyAndLowerSchemaCodecAndViews(prog, valueTypesInfo, verifyDiags,
                                             vcSnap.captured ? &vcSnap : nullptr)) {
        for (const auto &d : verifyDiags) {
          llvm::errs() << "[" << d.code << "] " << d.message;
          if (!d.span.file.empty()) {
            llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
          }
          llvm::errs() << '\n';
        }
        return 3;
      }
      if (!valueTypesInfo.empty() || programHasValueTypesP0B(prog)) {
        // Re-collect in case codec synthesis introduced FixedArray<T, N> locals.
        (void)collectAndVerifyValueTypes(prog, valueTypesInfo, verifyDiags);
      }
    }
    if (!valueTypesInfo.empty()) {
      if (!lowerValueTypesInProgram(prog, valueTypesInfo, verifyDiags)) {
        for (const auto &d : verifyDiags) {
          llvm::errs() << "[" << d.code << "] " << d.message;
          if (!d.span.file.empty()) {
            llvm::errs() << " (" << d.span.file << ":" << d.span.startLine << ":" << d.span.startCol << ")";
          }
          llvm::errs() << '\n';
        }
        return 3;
      }
    }
    if (hasCoros) {
      std::string coroErr;
      if (!lowerCoroutinesInProgram(prog, effects, coroInfo, coroErr)) {
        llvm::errs() << coroErr << '\n';
        return 3;
      }
    }
  }
  (void)usedSchemaCodec;
  (void)usedDetMathFixedPrng;

  // 2a-hash. Snapshot alpha-normalized 64-bit `fnSemanticHash` before whole-program SROA/inlining
  // so edits to comments, whitespace, line numbers, or unrelated functions keep unchanged hashes bit-identical!
  if (emitMode != "abi" && emitMode != "spirv") {
    computeAllFnSemanticHashes(prog);
  }

  // 2b. Run Tier-4 Core-IR Mid-End `HirValueSroaAndFlatArrayPass` on non-SPIRV/ABI non-coroutine modes.
  if (emitMode != "abi" && emitMode != "spirv" && coroInfo.empty()) {
    HirSroaOptOptions sroaOpts;
    sroaOpts.allowClassMethodInlining = (!useHotCalls && optLevel >= 2);
    sroaOpts.allowGlobalLoopHoisting = true;
    sroaOpts.allowSealedFieldFlattening = (optLevel >= 2 && emitOnlyFnIds.empty());
    (void)runHirValueSroaAndFlatArrayPass(prog, sroaOpts);
  }

  // 3. Dispatch emission mode.
  if (emitMode == "abi") {
    llvm::json::Value abiJson = nullptr;
    std::string abiErr;
    if (!emitHirAbiJson(prog, targetTriple, abiJson, abiErr)) {
      llvm::errs() << abiErr << '\n';
      return 3;
    }
    std::string text = canonicalJson(abiJson) + "\n";
    if (!writeTextOutput(outPath, text, ioErr)) {
      llvm::errs() << ioErr << '\n';
      return 2;
    }
    return 0;
  }

  if (emitMode == "bytecode") {
    BytecodeEmitOptions bcOpts;
    bcOpts.wireVersion = bytecodeVersion;
    bcOpts.codeVersion = codeVersion;
    bcOpts.useHotCalls = useHotCalls;
    bcOpts.moduleIdOverride = moduleIdOverride;
    bcOpts.abiHashOverride = abiHashOverride;
    bcOpts.staticSchemaHashOverride = staticSchemaHashOverride;
    bcOpts.coroInfo = coroInfo.empty() ? nullptr : &coroInfo;
    bcOpts.ecsV3Info = ecsV3Info.empty() ? nullptr : &ecsV3Info;
    bcOpts.ecsV4AccInfo = ecsV4AccInfo.empty() ? nullptr : &ecsV4AccInfo;
    bcOpts.valueTypesInfo = valueTypesInfo.empty() ? nullptr : &valueTypesInfo;

    BytecodeEmitResult bcRes;
    std::string bcErr;
    if (!emitUnifiedBytecode(prog, effects, bcOpts, bcRes, bcErr)) {
      llvm::errs() << bcErr << '\n';
      return 3;
    }
    if (!writeSidecarJson(outMetaPath, bcRes.tmetaJson, ioErr)) {
      llvm::errs() << ioErr << '\n';
      return 2;
    }
    if (!writeBinaryOutput(outPath, bcRes.bytes.data(), bcRes.bytes.size(), ioErr)) {
      llvm::errs() << ioErr << '\n';
      return 2;
    }
    return 0;
  }

  if (emitMode == "spirv") {
    GpuTargetSelection gpuSel;
    std::string tgtErr;
    if (!parseGpuTargetsCsv(gpuTargetsCsv, gpuSel, tgtErr)) {
      llvm::errs() << tgtErr << '\n';
      return 2;
    }
    SpirvEmitResult spvRes;
    std::string spvErr;
    if (!emitUnifiedGpuTargets(prog, kernelName, gpuSel, spvRes, spvErr)) {
      llvm::errs() << spvErr << '\n';
      return 3;
    }
    // Emit sibling .msl/.wgsl/.hlsl files when --out is specified in binary mode.
    if (!spirvJson && !outPath.empty()) {
      llvm::StringRef stem(outPath);
      if (stem.ends_with(".spv")) stem = stem.drop_back(4);
      if (gpuSel.msl && !writeTextOutput(stem.str() + ".msl", spvRes.mslSource, ioErr)) {
        llvm::errs() << ioErr << '\n';
        return 2;
      }
      if (gpuSel.wgsl && !writeTextOutput(stem.str() + ".wgsl", spvRes.wgslSource, ioErr)) {
        llvm::errs() << ioErr << '\n';
        return 2;
      }
      if (gpuSel.hlsl && !writeTextOutput(stem.str() + ".hlsl", spvRes.hlslSource, ioErr)) {
        llvm::errs() << ioErr << '\n';
        return 2;
      }
    }
    if (!writeSidecarJson(outMetaPath, spvRes.metadata, ioErr)) {
      llvm::errs() << ioErr << '\n';
      return 2;
    }
    if (spirvJson) {
      llvm::json::Array wordArr;
      wordArr.reserve(spvRes.words.size());
      for (uint32_t w : spvRes.words) wordArr.push_back(static_cast<int64_t>(w));
      llvm::json::Object obj{
          {"metadata", std::move(spvRes.metadata)},
          {"words", std::move(wordArr)},
          {"spirvMlir", spvRes.spirvMlirText},
      };
      if (gpuSel.msl) obj["msl"] = spvRes.mslSource;
      if (gpuSel.wgsl) obj["wgsl"] = spvRes.wgslSource;
      if (gpuSel.hlsl) obj["hlsl"] = spvRes.hlslSource;
      std::string text = canonicalJson(llvm::json::Value(std::move(obj))) + "\n";
      if (!writeTextOutput(outPath, text, ioErr)) {
        llvm::errs() << ioErr << '\n';
        return 2;
      }
      return 0;
    }
    if (!gpuSel.spirv) {
      std::string text = !spvRes.hlslSource.empty()
                             ? spvRes.hlslSource
                             : (!spvRes.wgslSource.empty() ? spvRes.wgslSource : spvRes.mslSource);
      if (!writeTextOutput(outPath, text, ioErr)) {
        llvm::errs() << ioErr << '\n';
        return 2;
      }
      return 0;
    }
    // Emit raw little-endian SPIR-V 1.3 (v2) or 1.5+ (v3) binary words (magic 0x07230203)
    std::vector<uint8_t> rawBytes;
    rawBytes.reserve(spvRes.words.size() * 4);
    for (uint32_t w : spvRes.words) {
      rawBytes.push_back(static_cast<uint8_t>(w & 0xFF));
      rawBytes.push_back(static_cast<uint8_t>((w >> 8) & 0xFF));
      rawBytes.push_back(static_cast<uint8_t>((w >> 16) & 0xFF));
      rawBytes.push_back(static_cast<uint8_t>((w >> 24) & 0xFF));
    }
    if (!writeBinaryOutput(outPath, rawBytes.data(), rawBytes.size(), ioErr)) {
      llvm::errs() << ioErr << '\n';
      return 2;
    }
    return 0;
  }

  if (emitMode == "aot-entry-obj") {
    cabi::AotEntryEmitOptions entryOpts;
    if (entryKind == "hot") entryOpts.kind = cabi::AotEntryKind::HotHostDll;
    else if (entryKind == "dll") entryOpts.kind = cabi::AotEntryKind::SharedLib;
    else entryOpts.kind = cabi::AotEntryKind::ExeMain;
    entryOpts.targetTriple = targetTriple;
    entryOpts.optLevel = optLevel;
    entryOpts.defaultEntry = entryName;
    entryOpts.wasmPic = wasmPic || (targetTriple.rfind("wasm32", 0) == 0 && entryKind == "hot");
    entryOpts.wasmAtomics = wasmAtomics;
    entryOpts.emitOnlyFnIds = emitOnlyFnIds;

    if (emitOnlyFnIds.empty() &&
        programHasVmTierFunctions(prog, vmTierPackagePrefixes, vmTierConcreteFns)) {
      BytecodeEmitOptions bcOpts;
      bcOpts.wireVersion = bytecodeVersion;
      bcOpts.codeVersion = codeVersion;
      bcOpts.useHotCalls = useHotCalls;
      bcOpts.moduleIdOverride = moduleIdOverride;
      bcOpts.abiHashOverride = abiHashOverride;
      bcOpts.staticSchemaHashOverride = staticSchemaHashOverride;
    bcOpts.coroInfo = coroInfo.empty() ? nullptr : &coroInfo;
    bcOpts.ecsV3Info = ecsV3Info.empty() ? nullptr : &ecsV3Info;
    bcOpts.ecsV4AccInfo = ecsV4AccInfo.empty() ? nullptr : &ecsV4AccInfo;
    bcOpts.valueTypesInfo = valueTypesInfo.empty() ? nullptr : &valueTypesInfo;
      BytecodeEmitResult bcRes;
      std::string bcErr;
      if (!emitUnifiedBytecode(prog, effects, bcOpts, bcRes, bcErr)) {
        llvm::errs() << bcErr << '\n';
        return 3;
      }
      entryOpts.companionBytecode = std::move(bcRes.bytes);
    }

    std::vector<uint8_t> entryBytes;
    std::string entryErr;
    if (!cabi::emitNativeAotEntryObj(prog, entryOpts, entryBytes, entryErr)) {
      llvm::errs() << entryErr << '\n';
      return 3;
    }
    if (!writeBinaryOutput(outPath, entryBytes.data(), entryBytes.size(), ioErr)) {
      llvm::errs() << ioErr << '\n';
      return 2;
    }
    return 0;
  }

  // MLIR / LLVM IR / Native Object emission
  AotEmitOptions aotOpts;
  if (emitMode == "mlir") aotOpts.emitKind = AotEmitKind::Mlir;
  else if (emitMode == "llvm-ir") aotOpts.emitKind = AotEmitKind::LlvmIr;
  else aotOpts.emitKind = AotEmitKind::Object;

  if (runtimeAbiStr == "tsfg_rt") aotOpts.runtimeAbi = RuntimeAbi::TsfgRt;
  else {
    llvm::errs() << "[tsfg-unified-cli] unsupported --runtime-abi value: " << runtimeAbiStr << " (only tsfg_rt is supported)\n";
    return 2;
  }
  aotOpts.aotProfile = aotProfile;
  aotOpts.targetTriple = targetTriple;
  aotOpts.targetIsa = targetIsa;
  aotOpts.optLevel = optLevel;
  aotOpts.useHotCalls = useHotCalls;
  aotOpts.isHotHostModule = (entryKind == "hot");
  aotOpts.wasmPic = wasmPic;
  aotOpts.wasmAtomics = wasmAtomics;
  if (!staticModuleSlugRaw.empty()) {
    aotOpts.staticModuleSlug = sanitizeStaticModuleSlug(staticModuleSlugRaw);
    aotOpts.staticModulePrefix = "tsfg_static_module_" + aotOpts.staticModuleSlug + "_";
    if (emitOnlyFnIds.empty() &&
        programHasVmTierFunctions(prog, vmTierPackagePrefixes, vmTierConcreteFns)) {
      BytecodeEmitOptions bcOpts;
      bcOpts.wireVersion = bytecodeVersion;
      bcOpts.codeVersion = codeVersion;
      bcOpts.useHotCalls = useHotCalls;
      bcOpts.moduleIdOverride = moduleIdOverride;
      bcOpts.abiHashOverride = abiHashOverride;
      bcOpts.staticSchemaHashOverride = staticSchemaHashOverride;
    bcOpts.coroInfo = coroInfo.empty() ? nullptr : &coroInfo;
    bcOpts.ecsV3Info = ecsV3Info.empty() ? nullptr : &ecsV3Info;
    bcOpts.ecsV4AccInfo = ecsV4AccInfo.empty() ? nullptr : &ecsV4AccInfo;
    bcOpts.valueTypesInfo = valueTypesInfo.empty() ? nullptr : &valueTypesInfo;
      BytecodeEmitResult bcRes;
      std::string bcErr;
      if (!emitUnifiedBytecode(prog, effects, bcOpts, bcRes, bcErr)) {
        llvm::errs() << bcErr << '\n';
        return 3;
      }
      aotOpts.companionBytecode = std::move(bcRes.bytes);
    }
  }
  aotOpts.emitOnlyFnIds = emitOnlyFnIds;
  aotOpts.vmTierPackagePrefixes = vmTierPackagePrefixes;
  aotOpts.vmTierConcreteFns = vmTierConcreteFns;
  aotOpts.coroInfo = coroInfo.empty() ? nullptr : &coroInfo;

  AotEmitResult aotRes;
  std::string aotErr;
  if (!emitUnifiedMlirOrAot(prog, effects, aotOpts, aotRes, aotErr)) {
    llvm::errs() << aotErr << '\n';
    return 3;
  }
  if (!writeSidecarJson(outMetaPath, aotRes.metadata, ioErr)) {
    llvm::errs() << ioErr << '\n';
    return 2;
  }
  if (!emitOptGoalsPath.empty()) {
    if (const auto *mObj = aotRes.metadata.getAsObject()) {
      if (const auto *og = mObj->get("optGoals")) {
        if (!writeSidecarJson(emitOptGoalsPath, *og, ioErr)) {
          llvm::errs() << ioErr << '\n';
          return 2;
        }
      }
    }
  }
  if (aotOpts.emitKind == AotEmitKind::Object) {
    if (!writeBinaryOutput(outPath, aotRes.objBytes.data(), aotRes.objBytes.size(), ioErr)) {
      llvm::errs() << ioErr << '\n';
      return 2;
    }
  } else {
    if (!writeTextOutput(outPath, aotRes.text, ioErr)) {
      llvm::errs() << ioErr << '\n';
      return 2;
    }
  }
  return 0;
}

} // namespace tsfg::unified
