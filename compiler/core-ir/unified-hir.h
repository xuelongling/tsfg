// SPDX-License-Identifier: MIT
// Unified Typed HIR (`tsfg.hir.v1`) C++ Data Model, JSON Parser, and Canonical Hashing.
#pragma once

#include "llvm/ADT/StringRef.h"
#include "llvm/Support/JSON.h"
#include <array>
#include <cstdint>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

struct HirSpan {
  std::string file;
  int32_t start = 0;
  int32_t end = 0;
  int32_t startLine = 0;
  int32_t startCol = 0;
  int32_t endLine = 0;
  int32_t endCol = 0;
};

struct HirDiagnostic {
  std::string code;
  std::string ruleId;
  std::string phase;
  std::string severity = "error";
  std::string message;
  HirSpan span;
};

struct HirExpr;
struct HirStmt;

struct HirObjProp {
  std::string key;
  std::unique_ptr<HirExpr> value;
  bool spread = false;
};

struct HirExpr {
  std::string kind;
  std::string type;
  std::string op;
  std::string name;
  std::string target;
  std::string intVal;
  std::string floatVal;
  std::string floatBits;
  bool boolVal = false;
  std::string strVal;
  std::vector<uint16_t> codeUnits;
  int32_t envDepth = 0;
  int32_t envSlot = 0;
  int32_t fieldIndex = 0;
  int32_t vtableSlot = 0;
  std::string ownerType;
  std::unique_ptr<HirExpr> left;
  std::unique_ptr<HirExpr> right;
  std::unique_ptr<HirExpr> cond;
  std::unique_ptr<HirExpr> thenExpr;
  std::unique_ptr<HirExpr> elseExpr;
  std::unique_ptr<HirExpr> receiver;
  std::vector<std::unique_ptr<HirExpr>> args;
  std::vector<HirObjProp> props;
  bool prefix = false;
  bool optional = false;
  bool delegate = false;
  std::vector<std::string> typeArgs;
  std::string convKind;
  HirSpan span;
};

struct HirSwitchCase {
  std::unique_ptr<HirExpr> test; // null => default
  std::vector<HirStmt> body;
  HirSpan span;
};

struct HirStmt {
  std::string kind;
  std::string name;
  std::string type;
  bool mutableVar = false;
  bool captured = false;
  int32_t envSlot = -1;
  std::string label;
  std::unique_ptr<HirExpr> expr;
  std::unique_ptr<HirStmt> init;
  std::unique_ptr<HirExpr> cond;
  std::unique_ptr<HirExpr> update;
  std::vector<HirStmt> thenStmts;
  std::vector<HirStmt> elseStmts;
  std::vector<HirStmt> body;
  std::vector<HirSwitchCase> cases;
  std::string catchVar;
  std::string catchType;
  bool hasCatch = false;
  std::vector<HirStmt> catchBody;
  std::vector<HirStmt> finallyBody;
  std::vector<std::string> iterVars;
  std::vector<std::string> iterTypes;
  bool freshEnv = false;
  HirSpan span;
};

struct HirField {
  std::string name;
  std::string type;
  int32_t index = 0;
  bool readonly = false;
  bool optional = false;
  bool isStatic = false;
  std::unique_ptr<HirExpr> defaultVal;
  bool netSync = false;
  bool hasNetBits = false;
  uint32_t netBits = 0;
  bool hasNetQuantize = false;
  double quantMin = 0.0;
  double quantMax = 0.0;
  double quantStep = 0.0;
  HirSpan span;
};

struct HirMethodSlot {
  std::string name;
  std::string functionId;
  std::string kind;
  int32_t vtableSlot = 0;
  bool isOverride = false;
  bool optional = false;
  std::vector<std::string> paramTypes;
  std::string returnType;
};

struct HirUnionVariant {
  std::string name;
  int32_t tagValue = 0;
  std::string type;
};

struct HirTypeDecl {
  std::string id;
  std::string name;
  std::string kind; // class | value | component | interface | struct_lit | tuple | tagged_union
  std::string modulePath;
  int32_t numericTypeId = 0;
  std::string baseClass;
  std::vector<std::string> implements;
  bool isAbi = false;
  std::vector<HirField> fields;
  std::vector<HirField> staticFields;
  std::vector<HirMethodSlot> methods;
  std::string constructorId;
  std::vector<std::string> implementingClasses;
  std::string discriminantField;
  uint16_t discriminantBits = 0;
  std::vector<HirUnionVariant> variants;
  std::string layoutHash;
  HirSpan span;
};

struct HirGlobal {
  std::string id;
  std::string name;
  std::string modulePath;
  int32_t slotIndex = 0;
  std::string type;
  bool mutableVar = false;
  bool exported = false;
  std::unique_ptr<HirExpr> initExpr;
  HirSpan span;
};

struct HirParam {
  std::string name;
  std::string type;
  bool optional = false;
  bool captured = false;
  int32_t envSlot = -1;
  std::unique_ptr<HirExpr> defaultVal;
  bool netSync = false;
  bool hasNetBits = false;
  uint32_t netBits = 0;
  bool hasNetQuantize = false;
  double quantMin = 0.0;
  double quantMax = 0.0;
  double quantStep = 0.0;
  HirSpan span;
};

struct HirCapture {
  std::string name;
  std::string type;
  int32_t slotIndex = 0;
  bool mutableVar = false;
  int32_t depth = 0;
};

struct HirEcsQueryParam {
  int32_t paramIndex = 0;
  std::string component;
  std::string componentId;
  std::string access; // read | write | lookup_read | lookup_write | event_reader | event_writer | res | res_mut
};

struct HirEcsFilterComponent {
  std::string component;
  std::string componentId;
};

struct HirEcsSystem {
  std::string name;
  std::string queryParam;
  std::string commandParam;
  std::vector<HirEcsQueryParam> accesses;
  std::vector<HirEcsFilterComponent> withComponents;
  std::vector<HirEcsFilterComponent> withoutComponents;
  std::vector<HirEcsFilterComponent> changedComponents;
  std::vector<HirParam> scalarParams;
  std::string stage;
  std::vector<std::string> before;
  std::vector<std::string> after;
  std::string onAdd;
  std::string onRemove;
  std::string hierarchyRelation;
  std::vector<HirEcsFilterComponent> pairs;
  bool rollbackSafe = false;
};

struct HirGpuBinding {
  int32_t paramIndex = 0;
  std::string name;
  int32_t binding = 0;
  std::string addressSpace; // storage_readonly | storage_readwrite | uniform
  std::string elementType;
};

struct HirGpuWorkgroupShared {
  std::string name;
  std::string elementType;
  int32_t count = 0;
  int32_t byteSize = 0;
  HirSpan span;
};

struct HirGpuKernel {
  std::string name;
  int32_t workgroupSize = 1;
  std::array<int32_t, 3> workgroupDims = {1, 1, 1};
  std::vector<HirGpuBinding> bindings;
  std::vector<HirGpuWorkgroupShared> sharedBuffers;
  int32_t totalSharedBytes = 0;
};

struct HirFnMeta {
  bool isTest = false;
  bool testDualTier = false;
  bool hasMaxFuel = false;
  bool hasMaxAllocBytes = false;
  bool isPropertyTest = false;
  bool rollbackSafe = false;
  bool isCoroutine = false;
  bool isValueCoroutine = false;
  uint64_t maxFuel = 0;
  uint64_t maxAllocBytes = 0;
  uint32_t propertyRuns = 0;
};

struct HirFunction {
  std::string id;
  std::string name;
  std::string kind; // function | method | getter | setter | constructor | static_method | closure | module_init | ecs_system | gpu_kernel
  std::string modulePath;
  std::string ownerClass;
  std::string parentFnId;
  bool exported = false;
  bool isAbi = false;
  bool isGenerator = false;
  std::vector<HirParam> params;
  std::string returnType;
  std::vector<HirCapture> captures;
  bool needsEnv = false;
  std::vector<HirCapture> ownEnvSlots;
  std::vector<std::string> markers;
  std::vector<std::string> effects;
  std::vector<std::string> directCalls;
  std::string signatureKey;
  std::string signatureHash;
  std::string effectHash;
  std::string captureLayoutHash;
  std::string semanticHash;
  std::optional<HirEcsSystem> ecsSystem;
  std::optional<HirGpuKernel> gpuKernel;
  std::optional<HirFnMeta> fnMeta;
  std::vector<HirStmt> body;
  HirSpan span;

  bool isCoroutine() const {
    if (isGenerator) return true;
    if (fnMeta && (fnMeta->isCoroutine || fnMeta->isValueCoroutine)) return true;
    for (const auto &m : markers) {
      if (m == "coroutine") return true;
    }
    return false;
  }

  bool isInterpreted() const {
    for (const auto &m : markers) {
      if (m == "interpreted") return true;
    }
    return false;
  }

  bool allowsInterpretedInHotLoop() const {
    for (const auto &m : markers) {
      if (m == "interpreted:allow_hot_loop") return true;
    }
    return false;
  }

  bool isFastMath() const {
    for (const auto &m : markers) {
      if (m == "fast_math" || m == "fastMath") return true;
    }
    return false;
  }
};

inline void promoteLeadingFastMathSentinel(HirFunction &hf) {
  auto isSentinelStmt = [](const HirStmt &st) -> bool {
    if (st.kind != "expr" || !st.expr) return false;
    if (st.expr->kind == "int_lit" && st.expr->intVal == "2052536948") return true;
    if (st.expr->kind == "str_lit" &&
        (st.expr->strVal == "use fast_math" || st.expr->strVal == "use fastMath")) {
      return true;
    }
    return false;
  };
  std::vector<HirStmt> *stmts = &hf.body;
  while (stmts->size() == 1 && (*stmts)[0].kind == "block") {
    stmts = &(*stmts)[0].body;
  }
  if (!stmts->empty() && isSentinelStmt((*stmts)[0])) {
    if (!hf.isFastMath()) hf.markers.push_back("fast_math");
    stmts->erase(stmts->begin());
  }
}

struct HirModule {
  std::string path;
  std::vector<std::string> imports;
  std::map<std::string, std::string> exports;
  std::string initFnId;
  std::vector<std::string> globalIds;
};

struct HirProgram {
  std::string schemaVersion;
  std::string target;
  std::string rootFile;
  std::vector<HirModule> modules;
  std::vector<std::string> initOrder;
  std::vector<HirTypeDecl> types;
  std::vector<HirGlobal> globals;
  std::vector<HirFunction> functions;
  std::map<std::string, std::string> exports;
  std::string staticSchemaKey;
  std::string staticSchemaHash;
  std::string abiHash;
  std::vector<HirDiagnostic> diagnostics;

  // Derived indexes populated after parse.
  std::map<std::string, size_t> fnIndexById;
  std::map<std::string, size_t> typeIndexById;
  std::map<std::string, size_t> typeIndexByName;
  std::map<std::string, size_t> globalIndexById;
  std::set<std::string> immutableValueTypeIds;
  bool hasFrozenValueImmutability = false;

  void buildIndexes();
  void freezeImmutableValueTypes();
  const HirFunction *findFunction(llvm::StringRef id) const;
  const HirTypeDecl *findType(llvm::StringRef idOrName) const;
  const HirGlobal *findGlobal(llvm::StringRef id) const;
};

// Parse `tsfg.hir.v1` JSON (either raw program object or `{status, program}` frontend envelope).
bool parseHirProgramJson(llvm::StringRef jsonText, HirProgram &out, std::string &errorOut);

// Canonical SHA-256 helpers (lowercase hex with `sha256:` prefix or raw 32 bytes).
std::array<uint8_t, 32> sha256Raw(llvm::StringRef data);
std::array<uint8_t, 32> sha256RawBytes(const uint8_t *data, size_t len);
std::string sha256Hex(llvm::StringRef data);
std::string sha256Prefixed(llvm::StringRef data);
std::array<uint8_t, 32> digestOrHash32(llvm::StringRef maybePrefixedHex);

// Unboxed VM-bridge ABI classification (`__tsfg_ub_<symbol>`) and normalized 64-bit `fnSemanticHash`.
struct FnUnboxedBridgeMeta {
  bool eligible = false;
  std::string unboxedSymbol;
  uint32_t scalarArgCount = 0;
  uint32_t vregArgCount = 0;
  uint32_t vregRetSlots = 0; // 0 (scalar/void), 1 (Vec3f/Vec4f/Quatf), or 4 (Mat4f)
};

uint32_t wideVecVregSlotsForType(llvm::StringRef rawType);
FnUnboxedBridgeMeta classifyFnUnboxedBridge(const HirProgram &prog, uint32_t fnIdx,
                                            bool expectsEnv = false,
                                            llvm::StringRef staticPrefix = "");
void computeAllFnSemanticHashes(HirProgram &prog);
std::string computeFnSemanticHash(const HirProgram &prog, const HirFunction &fn);
uint64_t fnSemanticHashHexToU64(llvm::StringRef hex16);
llvm::json::Array buildFunctionHashesJson(const HirProgram &prog,
                                          const std::vector<bool> &expectsEnvMask = {},
                                          llvm::StringRef staticPrefix = "");

// Canonical sorted JSON printing (deterministic byte output).
std::string canonicalJson(const llvm::json::Value &val);

// Type string classification utilities matching `tsfg_prelude.go`.
bool isScalarType(llvm::StringRef t);
bool isIntScalarType(llvm::StringRef t);
bool isSignedIntType(llvm::StringRef t);
int intScalarBits(llvm::StringRef t);
bool isFloatScalarType(llvm::StringRef t);
bool isNumericType(llvm::StringRef t);
bool isArrayType(llvm::StringRef t);
bool isFixedArrayType(llvm::StringRef t);
bool parseFixedArrayType(llvm::StringRef t, std::string &elemOut, uint32_t &lenOut);
std::string unwrapGenericArg(llvm::StringRef t, llvm::StringRef prefix);
bool isReadSpanType(llvm::StringRef t);
bool isMutSpanType(llvm::StringRef t);
bool isSpanType(llvm::StringRef t);
bool isReadScratchSpanType(llvm::StringRef t);
bool isMutScratchSpanType(llvm::StringRef t);
bool isScratchSpanType(llvm::StringRef t);
bool isScratchArenaType(llvm::StringRef t);
bool isVecMathType(llvm::StringRef t);
bool isByteReaderType(llvm::StringRef t);
bool isByteWriterType(llvm::StringRef t);
bool isByteViewType(llvm::StringRef t);
bool isStringViewType(llvm::StringRef t);
bool isStorageReadBufferType(llvm::StringRef t);
bool isStorageBufferType(llvm::StringRef t);
bool isUniformBufferType(llvm::StringRef t);
bool isWorkgroupSharedType(llvm::StringRef t);
bool isSimdMathValueType(llvm::StringRef t);
bool isMapType(llvm::StringRef t);
bool isSetType(llvm::StringRef t);
bool isHandleType(llvm::StringRef t);
bool isFunctionType(llvm::StringRef t);
bool isUnionType(llvm::StringRef t);
std::string stripNullish(llvm::StringRef t);
bool isManagedRefType(llvm::StringRef t, const HirProgram &prog);
bool isValueType(llvm::StringRef t, const HirProgram &prog);
bool valueTypeNeedsDefensiveClone(llvm::StringRef t, const HirExpr *srcExpr, const HirProgram &prog);

// Parse float64 / float32 / float16 raw IEEE 754 bit patterns from `floatBits` or `floatVal`.
uint64_t parseFloat64Bits(const HirExpr &expr);
uint32_t parseFloat32Bits(const HirExpr &expr);
uint32_t parseFloat16AsF32Bits(const HirExpr &expr);
int64_t parseInt64Val(llvm::StringRef s);
uint64_t parseUint64Val(llvm::StringRef s);

// Encode UTF-8 string to UTF-16 code units if `codeUnits` was omitted.
std::vector<uint16_t> utf8ToUtf16(llvm::StringRef s);

} // namespace tsfg::unified
