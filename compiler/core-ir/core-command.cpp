// SPDX-License-Identifier: MIT
#include "core-command.h"
#include "bytecode.h"
#include "core-verify.h"
#include "closure.h"
#include "formal-closure.h"
#include "formal-exception.h"
#include "common-program.h"
#include "common-program-command.h"
#include "system-query.h"
#include "dialect.h"
#include "exception.h"
#include "nullable.h"
#include "nullable-wire.h"
#include "string-core.h"
#include "string-wire.h"
#include "array-core.h"
#include "array-owner-proof.h"
#include "array-wire.h"
#include "kernel-access.h"
#include "mlir/Dialect/Func/IR/FuncOps.h"
#include "mlir/Dialect/ControlFlow/IR/ControlFlowOps.h"
#include "mlir/IR/DialectRegistry.h"
#include "mlir/IR/Verifier.h"
#include "mlir/Parser/Parser.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Support/Program.h"
#include <algorithm>
#include <iostream>
#include <memory>
#include <string>
#if defined(_WIN32)
#include <cstdio>
#include <fcntl.h>
#include <io.h>
#endif

namespace {
constexpr size_t referenceByteBudget = 8388608;
// Private candidate output is validated in full before publishing any bytes.
class ReferenceOutput final : public llvm::raw_ostream {
  std::string bytes;
  bool overflow = false;
  void write_impl(const char *data, size_t size) override {
    if (overflow) return;
    if (size > referenceByteBudget - bytes.size()) { overflow = true; return; }
    bytes.append(data, size);
  }
  uint64_t current_pos() const override { return bytes.size(); }
public:
  ReferenceOutput() : llvm::raw_ostream(true) {}
  bool exceeded() const { return overflow; }
  llvm::StringRef value() const { return bytes; }
};
// All ordinary Core producers publish at most8MiB. Bound stdin before retaining
// or parsing it; the overflow sentinel is observed but never appended.
int readCoreInput(std::string &bytes, llvm::StringRef budgetCode) {
  if (llvm::sys::ChangeStdinToBinary()) return 2;
  char chunk[4096];
  while (true) {
    const size_t remaining = referenceByteBudget - bytes.size();
    const auto requested = std::min(sizeof(chunk), remaining + 1);
    std::cin.read(chunk, static_cast<std::streamsize>(requested));
    const auto count = std::cin.gcount();
    if (count < 0) return 2;
    if (static_cast<size_t>(count) > remaining) {
      llvm::errs() << budgetCode << " input exceeds candidate byte budget\n";
      return 3;
    }
    bytes.append(chunk, static_cast<size_t>(count));
    if (std::cin.eof()) return 0;
    if (!std::cin) return 2;
  }
}
} // namespace

int tsfg::runCoreCommand(int argc, char **argv, const CoreNativeCommands *native) {
  if (argc >= 2 && llvm::StringRef(argv[1]) == "--tsfg-unified-v1") {
    if (!native || !native->unified) {
      llvm::errs() << "[core-ir-command-role] --tsfg-unified-v1 requires the full native compiler\n";
      return 2;
    }
    return native->unified(argc, argv);
  }
  const bool value = argc==4&&llvm::StringRef(argv[1])=="--common-program"&&
    (llvm::StringRef(argv[2])=="--value-llvm"||llvm::StringRef(argv[2])=="--value-mlir");
  if (value && !native) {
    llvm::errs() << "[core-ir-command-role] fixed-value IR commands require the full compiler\n";
    return 2;
  }
  const bool common = (argc == 3||value) && llvm::StringRef(argv[1]) == "--common-program";
  const bool query = argc == 3 && llvm::StringRef(argv[1]) == "--system-query";
  if (common || query) {
    const auto command = llvm::StringRef(argv[2]);
    if (!value && command != "--canonicalize" && command != "--optimize" &&
        !(common && (command == "--component-layouts" || command == "--borrow-proof" || command == "--emit-bytecode" || command == "--gpu-binding-plan")) &&
        !(query && (command == "--effects" || command == "--cpu-batch" ||
          command == "--cpu-llvm" || command == "--llvm-ir" ||
          command == "--canonicalize-llvm-ir" || command == "--tmeta" ||
          command == "--canonicalize-tmeta"))) {
      llvm::errs() << "[core-ir-command] expected --canonicalize with IR on stdin\n";
      return 2;
    }
    std::string bytes;
    const int status = tsfg::commonProgram::readCoreInput(bytes);
    if (status) return status;
    mlir::DialectRegistry registry;
    tsfg::registerCoreDialect(registry);
    if (common) tsfg::commonProgram::registerDialect(registry);
    if (query) {
      tsfg::systemQuery::registerDialect(registry);
      tsfg::systemQuery::registerBatchDialects(registry);
      tsfg::systemQuery::registerCpuLLVMDialects(registry);
    }
    registry.insert<mlir::func::FuncDialect, mlir::cf::ControlFlowDialect>();
    mlir::MLIRContext context(registry);
    context.disableMultithreading();
    if (common && command == "--gpu-binding-plan")
      return tsfg::commonProgram::runGpuBindingInput(bytes, context);
    if (query && command == "--canonicalize-llvm-ir")
      return tsfg::systemQuery::canonicalizeCpuLLVMIR(bytes, context);
    if (query && command == "--canonicalize-tmeta")
      return tsfg::systemQuery::canonicalizeTmeta(bytes, context);
    auto module = mlir::parseSourceString<mlir::ModuleOp>(bytes, &context);
    if (!module) {
      llvm::errs() << "[core-ir-invalid] parse or verification failed\n";
      return 3;
    }
    if (value) return native->fixedValue(*module, command, argv[3]);
    if (common) return tsfg::commonProgram::runCoreModule(*module, command);
    if (command == "--tmeta") {
      tsfg::commonProgram::Json metadata = nullptr;
      return mlir::succeeded(tsfg::systemQuery::produceTmeta(*module, metadata))
        ? tsfg::systemQuery::printTmeta(metadata) : 3;
    }
    if (tsfg::systemQuery::isCpuLLVM(*module)) {
      if (command == "--cpu-batch") {
        llvm::errs() << "[core-ir-query-llvm] LLVM dialect is not a batch input\n";
        return 3;
      }
      tsfg::commonProgram::Json effects = nullptr;
      if (mlir::failed(tsfg::systemQuery::verifyCpuLLVM(*module, command == "--effects" ? &effects : nullptr))) return 3;
      if (command == "--llvm-ir") return tsfg::systemQuery::printCpuLLVMIR(*module);
      return command == "--effects" ? tsfg::commonProgram::printCoreJson(effects)
        : tsfg::commonProgram::printCoreModule(*module);
    }
    if (command == "--cpu-llvm" || command == "--llvm-ir") {
      if (mlir::failed(tsfg::systemQuery::lowerCpuLLVM(*module))) return 3;
      return command == "--llvm-ir" ? tsfg::systemQuery::printCpuLLVMIR(*module)
        : tsfg::commonProgram::printCoreModule(*module);
    }
    if (tsfg::systemQuery::isCpuBatch(*module)) {
      tsfg::commonProgram::Json effects = nullptr;
      if (mlir::failed(tsfg::systemQuery::verifyCpuBatch(*module, command == "--effects" ? &effects : nullptr))) return 3;
      return command == "--effects" ? tsfg::commonProgram::printCoreJson(effects)
        : tsfg::commonProgram::printCoreModule(*module);
    }
    if (command == "--cpu-batch")
      return mlir::succeeded(tsfg::systemQuery::lowerCpuBatch(*module))
        ? tsfg::commonProgram::printCoreModule(*module) : 3;
    if (command == "--effects") {
      tsfg::commonProgram::Json effects = nullptr;
      return mlir::succeeded(tsfg::systemQuery::analyzeEffects(*module, effects))
        ? tsfg::commonProgram::printCoreJson(effects) : 3;
    }
    return mlir::succeeded(tsfg::systemQuery::verifyAndBind(*module))
      ? tsfg::commonProgram::printCoreModule(*module) : 3;
  }
  if (argc>1 && llvm::StringRef(argv[1])=="--array-owner-proof")
    return tsfg::arrays::ownerproof::ownerProofCommand(argc);
  if (argc == 2 && llvm::StringRef(argv[1]) == "--canonicalize-exception-candidate")
    return tsfg::exception::canonicalizeCandidate();
  const auto name = argc == 2 ? llvm::StringRef(argv[1]) : llvm::StringRef();
  const bool nativeCommand = name == "--emit-native-llvm" || name == "--emit-native-object" ||
    name == "--emit-program-llvm" || name == "--emit-program-object" || name == "--inspect-native-instructions";
  if (nativeCommand && !native) {
    llvm::errs() << "[core-ir-command-role] native commands require the full native compiler\n";
    return 2;
  }
  if (name == "--inspect-native-instructions") return native->inspect();
  if (argc != 2 || (llvm::StringRef(argv[1]) != "--canonicalize" &&
                    llvm::StringRef(argv[1]) != "--emit-bytecode" &&
                    llvm::StringRef(argv[1]) != "--emit-native-llvm" &&
                    llvm::StringRef(argv[1]) != "--emit-native-object" &&
                    llvm::StringRef(argv[1]) != "--emit-program-llvm" &&
                    llvm::StringRef(argv[1]) != "--emit-program-object" &&
                    llvm::StringRef(argv[1]) != "--emit-nullable-candidate" &&
                    llvm::StringRef(argv[1]) != "--emit-string-candidate" &&
                    llvm::StringRef(argv[1]) != "--emit-array-candidate" &&
                    llvm::StringRef(argv[1]) != "--optimize")) {
    llvm::errs() << "[core-ir-command] expected --canonicalize with IR on stdin\n";
    return 2;
  }
  const bool stringWire = llvm::StringRef(argv[1]) == "--emit-string-candidate";
  const bool arrayWire = llvm::StringRef(argv[1]) == "--emit-array-candidate";
  std::string packetInput;
  {
    const int result = readCoreInput(packetInput, arrayWire ? "[core-ir-array-budget]" : stringWire ? "[core-ir-string-budget]" : "[core-ir-input-budget]");
    if (result) {
      if (result == 2) llvm::errs() << "[core-ir-input] cannot read stdin\n";
      return result;
    }
  }
  const auto input = llvm::MemoryBuffer::getMemBuffer(packetInput, "<stdin>", false);
  if (tsfg::exception::mentionsPrivate(input->getBuffer())) {
    llvm::errs() << (llvm::StringRef(argv[1]) == "--emit-bytecode"
      ? "[r04-core-exception-unsupported] wire9 cannot encode a private exception candidate\n"
      : "[core-ir-exception-private-mode] private exception candidate requires its explicit command\n");
    return 3;
  }
  mlir::DialectRegistry registry;
  tsfg::registerCoreDialect(registry);
  tsfg::closure::registerDialect(registry);
  tsfg::formalException::registerDialect(registry);
  tsfg::nullable::registerDialect(registry);
  tsfg::strings::registerDialect(registry);
  tsfg::arrays::registerDialect(registry);
  registry.insert<mlir::func::FuncDialect, mlir::cf::ControlFlowDialect>();
  mlir::MLIRContext context(registry);
  context.disableMultithreading();
  auto module = mlir::parseSourceString<mlir::ModuleOp>(input->getBuffer(), &context);
  if (!module) {
    llvm::errs() << "[core-ir-invalid] parse or verification failed\n";
    return 3;
  }
  const bool closureCandidate = tsfg::closure::usesCandidate(*module);
  const bool formalClosure = tsfg::formalClosure::uses(*module);
  const bool formalException = tsfg::formalException::uses(*module);
  if (tsfg::commonProgram::uses(*module)) {
    llvm::errs() << "[core-ir-common-private-mode] complete Common input requires --common-program\n";
    return 3;
  }
  const bool reference = module->getOperation()->hasAttr("tsfg_core.reference");
  const bool nullable = tsfg::nullable::usesCandidate(*module);
  const bool stringCandidate = tsfg::strings::usesCandidate(*module);
  const bool arrayCandidate = tsfg::arrays::usesCandidate(*module);
  const bool kernelCandidate = tsfg::kernelGlobal::usesCandidate(*module);
  const bool nullableWire = llvm::StringRef(argv[1]) == "--emit-nullable-candidate";
  const bool privateCandidate = reference || nullable || arrayCandidate ||
    (closureCandidate && !formalClosure) || kernelCandidate || module->getOperation()->hasAttr("tsfg_core.string");
  auto version = module->getOperation()->getAttrOfType<mlir::StringAttr>("tsfg_core.version");
  if (!version || version.getValue() != (privateCandidate ? "0.9.0" : "0.12.0")) {
    llvm::errs() << (arrayCandidate ? "[core-ir-array-identity]" : stringCandidate ? "[core-ir-string-identity]" : "[core-ir-identity]")
                 << " expected exact current Core IR identity\n";
    return 3;
  }
  if (mlir::failed(mlir::verify(*module))) {
    llvm::errs() << "[core-ir-invalid] verification failed\n";
    return 3;
  }
  const bool optimizeFinite = name == "--optimize" && !formalClosure && !formalException && !privateCandidate &&
    module->getOperation()->hasAttr("tsfg_core.finite_domains");
  if (mlir::failed(tsfg::verifyCoreModule(*module,optimizeFinite))) return 3;
  if (formalException && (nativeCommand || name == "--emit-bytecode" || nullableWire || stringWire || arrayWire)) {
    llvm::errs() << "[r04-core-exception-unsupported] the current wire and native consumers do not encode exceptional control\n";
    return 3;
  }
  if (nativeCommand) return native->emit(*module, name);
  if (closureCandidate && (nullableWire || llvm::StringRef(argv[1]) == "--emit-bytecode")) {
    llvm::errs() << "[r04-core-closure-unsupported] wire9 cannot encode a closure candidate module\n";
    return 3;
  }
  if (arrayCandidate && (nullableWire || llvm::StringRef(argv[1]) == "--emit-bytecode")) {
#if defined(_WIN32)
    // This private wire diagnostic has an exact LF byte contract. LLVM exposes
    // binary mode helpers for stdin/stdout only; use their CRT mechanism here.
    if (_setmode(_fileno(stderr), _O_BINARY) == -1) return 3;
#endif
    llvm::errs() << "[r04-core-array-unsupported] Array candidate has no wire encoding\n";
    return 3;
  }
  if (kernelCandidate && (nullableWire || llvm::StringRef(argv[1]) == "--emit-bytecode")) {
#if defined(_WIN32)
    if (_setmode(_fileno(stderr), _O_BINARY) == -1) return 3;
#endif
    llvm::errs() << "[r04-core-kernel-unsupported] GlobalId proof candidate has no wire encoding\n";
    return 3;
  }
  if (module->getOperation()->hasAttr("tsfg_core.string") && (nullableWire || llvm::StringRef(argv[1]) == "--emit-bytecode")) {
    llvm::errs() << "[r04-core-string-unsupported] String candidate has no wire encoding\n";
    return 3;
  }
  if (arrayWire) {
    if (!arrayCandidate) {
      llvm::errs() << "[r04-core-array-required] --emit-array-candidate requires a marked Array candidate module\n";
      return 3;
    }
    std::vector<uint8_t> packet;
    if (mlir::failed(tsfg::arrayCandidateBytecode(*module, packet))) return 3;
    if (llvm::sys::ChangeStdoutToBinary()) return 3;
    llvm::outs().write(reinterpret_cast<const char *>(packet.data()), packet.size());
    return 0;
  }
  if (stringWire) {
    if (!module->getOperation()->hasAttr("tsfg_core.string")) {
      llvm::errs() << "[r04-core-string-required] --emit-string-candidate requires a marked String candidate module\n";
      return 3;
    }
    std::vector<uint8_t> packet;
    if (mlir::failed(tsfg::stringCandidateBytecode(*module, packet))) return 3;
    llvm::sys::ChangeStdoutToBinary();
    llvm::outs().write(reinterpret_cast<const char *>(packet.data()), packet.size());
    return 0;
  }
  if (nullableWire) {
    if (!nullable) {
      llvm::errs() << "[r04-core-nullable-required] --emit-nullable-candidate requires a marked nullable candidate module\n";
      return 3;
    }
    std::vector<uint8_t> packet;
    if (mlir::failed(tsfg::nullableCandidateBytecode(*module, packet))) return 3;
    llvm::sys::ChangeStdoutToBinary();
    llvm::outs().write(reinterpret_cast<const char *>(packet.data()), packet.size());
    return 0;
  }
  if (llvm::StringRef(argv[1]) == "--emit-bytecode") {
    if (nullable) {
      llvm::errs() << "[r04-core-nullable-unsupported] wire9 cannot encode a nullable candidate module\n";
      return 3;
    }
    if (module->getOperation()->hasAttr("tsfg_core.reference")) {
      llvm::errs() << "[r04-core-reference-unsupported] wire9 cannot encode a reference candidate module\n";
      return 3;
    }
    std::vector<uint8_t> packet;
    if (mlir::failed(tsfg::verifiedBytecode(*module, packet))) return 3;
    llvm::sys::ChangeStdoutToBinary();
    llvm::outs().write(reinterpret_cast<const char *>(packet.data()), packet.size());
    return 0;
  }
  if (formalException || reference || nullable || stringCandidate || arrayCandidate || closureCandidate || kernelCandidate) {
    ReferenceOutput output;
    module->print(output, mlir::OpPrintingFlags().printGenericOpForm());
    output << '\n';
    if (output.exceeded()) {
      llvm::errs() << (kernelCandidate ? "[core-ir-kernel-budget]" : arrayCandidate ? "[core-ir-array-budget]" : stringCandidate ? "[core-ir-string-budget]" :
                       closureCandidate ? "[core-ir-closure-budget]" : nullable ? "[core-ir-nullable-budget]" : "[core-ir-reference-budget]")
                   << " output exceeds candidate byte budget\n";
      return 3;
    }
    llvm::outs() << output.value();
  } else {
    module->print(llvm::outs(), mlir::OpPrintingFlags().printGenericOpForm());
    llvm::outs() << '\n';
  }
  return 0;
}
