// SPDX-License-Identifier: MIT
// Shared opcode definitions, module compiler, and function compiler context
// for Unified HIR -> Verified `TSFGR05B` v3 (and v2-compat) Binary Bytecode.
#pragma once

#include "unified-bytecode.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <functional>
#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace tsfg::unified::bc {

// Exact TSFGR05B opcodes (v1/v2: 0..105, v3: 106..173).
enum Op : uint8_t {
  OP_NOP = 0,
  OP_FUEL = 1,
  OP_CONST_I32 = 2,
  OP_CONST_BOOL = 3,
  OP_CONST_UNDEF = 4,
  OP_CONST_NULL = 5,
  OP_CONST_F64 = 6,
  OP_MOV = 7,

  OP_ADD_I32 = 10,
  OP_SUB_I32 = 11,
  OP_MUL_I32 = 12,
  OP_DIV_I32 = 13,
  OP_REM_I32 = 14,
  OP_NEG_I32 = 15,
  OP_BIT_AND = 16,
  OP_BIT_OR = 17,
  OP_BIT_XOR = 18,
  OP_SHL_I32 = 19,
  OP_SHR_I32 = 20,
  OP_USHR_I32 = 21,
  OP_LT_I32 = 22,
  OP_LE_I32 = 23,
  OP_GT_I32 = 24,
  OP_GE_I32 = 25,

  OP_ADD_F64 = 26,
  OP_SUB_F64 = 27,
  OP_MUL_F64 = 28,
  OP_DIV_F64 = 29,
  OP_LT_F64 = 30,

  OP_STRICT_EQ = 31,
  OP_BOOL_NOT = 32,
  OP_NARROW_I32 = 33,

  OP_BR = 34,
  OP_COND_BR = 35,
  OP_RET = 36,

  OP_CALL_DIRECT = 37,
  OP_MAKE_CLOSURE = 38,
  OP_CALL_INDIRECT = 39,

  OP_GLOBAL_GET = 40,
  OP_GLOBAL_SET = 41,

  OP_NEW_OBJ = 42,
  OP_CLONE_OBJ = 43,
  OP_FIELD_GET = 44,
  OP_FIELD_SET = 45,
  OP_CALL_METHOD = 46,

  OP_ARRAY_NEW = 47,
  OP_ARRAY_LEN = 48,
  OP_ARRAY_GET = 49,
  OP_ARRAY_SET = 50,
  OP_SPAN_NEW = 51,
  OP_SPAN_RELEASE = 52,

  OP_THROW_EXC = 53,
  OP_CATCH_TAKE = 54,
  OP_HOST_CALL = 55,
  OP_GC_SAFEPOINT = 56,

  OP_BIT_NOT = 57,
  OP_NEG_F64 = 58,
  OP_LE_F64 = 59,
  OP_GT_F64 = 60,
  OP_GE_F64 = 61,
  OP_ASSERT_NON_NULL = 62,
  OP_ARRAY_RESIZE = 63,
  OP_GET_TYPE_ID = 64,
  OP_MARK_UNINIT = 65,
  OP_MARK_INIT = 66,
  OP_CHECK_INIT = 67,
  OP_NEW_OBJ_DYN = 68,
  OP_UNREACHABLE_TRAP = 69,

  OP_CONST_STR = 70,
  OP_STR_LEN = 71,
  OP_STR_CONCAT = 72,
  OP_STR_SLICE = 73,
  OP_STR_CHAR_CODE_AT = 74,

  OP_ADD_DYN = 75,
  OP_SUB_DYN = 76,
  OP_MUL_DYN = 77,
  OP_DIV_DYN = 78,
  OP_LT_DYN = 79,
  OP_LE_DYN = 80,
  OP_GT_DYN = 81,
  OP_GE_DYN = 82,
  OP_NEG_DYN = 83,

  OP_CONST_I64 = 84,
  OP_CONST_U32 = 85,
  OP_CONST_U64 = 86,
  OP_CONST_F32 = 87,
  OP_ADD_I64 = 88,
  OP_SUB_I64 = 89,
  OP_MUL_I64 = 90,
  OP_DIV_I64 = 91,
  OP_REM_I64 = 92,
  OP_LT_I64 = 93,
  OP_LE_I64 = 94,
  OP_GT_I64 = 95,
  OP_GE_I64 = 96,
  OP_DIV_U32 = 97,
  OP_REM_U32 = 98,
  OP_LT_U32 = 99,
  OP_LE_U32 = 100,
  OP_GT_U32 = 101,
  OP_GE_U32 = 102,
  OP_F32_ROUND = 103,
  OP_INT_WRAP = 104,
  OP_REM_DYN = 105,

  // --- v3 opcodes (106..173) ---
  OP_CALL_HOT = 106,
  OP_CALL_VTABLE = 107,
  OP_ENV_NEW = 108,
  OP_ENV_GET = 109,
  OP_ENV_SET = 110,
  OP_MAP_NEW = 111,
  OP_MAP_GET = 112,
  OP_MAP_SET = 113,
  OP_MAP_HAS = 114,
  OP_MAP_DELETE = 115,
  OP_MAP_SIZE = 116,
  OP_SET_NEW = 117,
  OP_SET_ADD = 118,
  OP_SET_HAS = 119,
  OP_SET_DELETE = 120,
  OP_SET_SIZE = 121,
  OP_ARRAY_PUSH = 122,
  OP_ARRAY_POP = 123,
  OP_SPAN_MUT_NEW = 124,
  OP_SPAN_SET = 125,
  OP_SHL_I64 = 126,
  OP_SHR_I64 = 127,
  OP_USHR_I64 = 128,
  OP_DIV_U64 = 129,
  OP_REM_U64 = 130,
  OP_LT_U64 = 131,
  OP_LE_U64 = 132,
  OP_GT_U64 = 133,
  OP_GE_U64 = 134,
  OP_ADD_F32 = 135,
  OP_SUB_F32 = 136,
  OP_MUL_F32 = 137,
  OP_DIV_F32 = 138,
  OP_REM_F32 = 139,
  OP_NEG_F32 = 140,
  OP_LT_F32 = 141,
  OP_LE_F32 = 142,
  OP_GT_F32 = 143,
  OP_GE_F32 = 144,
  OP_MATH_UNARY = 145,
  OP_MATH_BINARY = 146,
  OP_CONV_SCALAR = 147,
  OP_STR_VIEW = 148,
  OP_STR_TO_STRING = 149,
  OP_TYPEOF_OP = 150,
  OP_INSTANCEOF_OP = 151,
  OP_ECS_COL_GET = 152,
  OP_ECS_COL_SET = 153,
  OP_STR_TO_CASE = 154,
  OP_CONSOLE_LOG = 155,
  OP_STR_VIEW_LEN = 156,
  OP_STR_VIEW_BYTE_AT = 157,
  OP_COLLECTION_ENTRIES = 158,
  OP_F16_ROUND = 159,
  OP_SCRATCH_MARK = 160,
  OP_SCRATCH_REWIND = 161,
  OP_SCRATCH_ALLOC_SPAN = 162,
  OP_SCRATCH_ALLOC_READ_SPAN = 163,
  OP_SCRATCH_SPAN_LEN = 164,
  OP_SCRATCH_SPAN_GET = 165,
  OP_SCRATCH_SPAN_SET = 166,
  OP_VEC_OP = 167,
  OP_VEC_FIELD_GET = 168,
  OP_BYTE_VIEW_NEW = 169,
  OP_BYTE_VIEW_RELEASE = 170,
  OP_BYTE_OP = 171,
  OP_CALL_HOST = 172,
  OP_SCRATCH_WRITE = 173,

  // --- Phase 5 S9: Guards & Pre-Baked W^X Macro Bank (174..183) ---
  OP_GUARD_FN_ID = 174,
  OP_GUARD_SHAPE = 175,
  OP_MACRO_ARITH_I32 = 176,
  OP_MACRO_ARITH_F32 = 177,
  OP_MACRO_ARITH_F64 = 178,
  OP_MACRO_VEC_MATH = 179,
  OP_MACRO_BRANCH_LOOP = 180,
  OP_MACRO_FIELD_IC = 181,
  OP_MACRO_ARRAY_SPAN = 182,
  OP_MACRO_SOA_ECS = 183,

  // --- Phase 5 S10: DynamicChunk `ecs_chunk_len` & Dual-ISA Zero-FMA `vcol_*` SIMD Opcodes (184..195) ---
  OP_ECS_CHUNK_LEN = 184,
  OP_VCOL_ADD_F32 = 185,
  OP_VCOL_SUB_F32 = 186,
  OP_VCOL_MUL_F32 = 187,
  OP_VCOL_DIV_F32 = 188,
  OP_VCOL_MUL_ADD_F32 = 189,
  OP_VCOL_SCALE_ADD_F32 = 190,
  OP_VCOL_ADD_I32 = 191,
  OP_VCOL_SUB_I32 = 192,
  OP_VCOL_MUL_I32 = 193,
  OP_VCOL_DIV_I32 = 194,
  OP_VCOL_ADD_F64 = 195,
};

enum GuardFnMode : uint16_t {
  GUARD_CLOSURE_FN_ID = 0,
  GUARD_VAL_TAG = 1,
  GUARD_VTABLE_TYPE_ID = 2,
  GUARD_DIRECT_FN_UNPATCHED = 3,
};

enum MacroArithI32 : uint8_t {
  MACRO_MADD_I32 = 0,
  MACRO_MSUB_I32 = 1,
  MACRO_ADD_MUL_IMM_I32 = 2,
  MACRO_MUL_ADD_IMM_I32 = 3,
  MACRO_SCALE_ADD_I32 = 4,
  MACRO_SCALE_SUB_I32 = 5,
  MACRO_SHL_ADD_I32 = 6,
  MACRO_CLAMP_I32 = 7,
};

enum MacroBranchLoop : uint8_t {
  MACRO_BR_IF_LT_I32 = 0,
  MACRO_BR_IF_LE_I32 = 1,
  MACRO_BR_IF_GE_I32 = 2,
  MACRO_BR_IF_GT_I32 = 3,
  MACRO_BR_IF_EQ_I32 = 4,
  MACRO_BR_IF_NE_I32 = 5,
  MACRO_BR_IF_LT_IMM_I32 = 6,
  MACRO_FUEL_INC_LT_BR_I32 = 7,
};

inline constexpr int32_t kMacroImm29Min = -(1 << 28);
inline constexpr int32_t kMacroImm29Max = (1 << 28) - 1;

inline uint8_t unpackMacroSub(int32_t imm32) {
  return static_cast<uint8_t>(static_cast<uint32_t>(imm32) & 0x7u);
}

inline int32_t packMacroImm29(uint8_t sub, int32_t imm29) {
  uint32_t bits = (static_cast<uint32_t>(imm29) << 3) | static_cast<uint32_t>(sub & 0x7u);
  return static_cast<int32_t>(bits);
}

inline int32_t packMacroRegs(uint8_t sub, uint16_t c, uint16_t d = 0, uint16_t aux9 = 0) {
  uint32_t bits = static_cast<uint32_t>(sub & 0x7u) |
                  ((static_cast<uint32_t>(c) & 0x3FFu) << 3) |
                  ((static_cast<uint32_t>(d) & 0x3FFu) << 13) |
                  ((static_cast<uint32_t>(aux9) & 0x1FFu) << 23);
  return static_cast<int32_t>(bits);
}

inline uint16_t unpackMacroRegC(int32_t imm32) {
  return static_cast<uint16_t>((static_cast<uint32_t>(imm32) >> 3) & 0x3FFu);
}

inline uint16_t unpackMacroRegD(int32_t imm32) {
  return static_cast<uint16_t>((static_cast<uint32_t>(imm32) >> 13) & 0x3FFu);
}

inline constexpr uint16_t kVcolDstReservedMask = 0xE000u;
inline constexpr uint32_t kVcolImmReservedMask = 0xF000F000u;

inline uint16_t packVcolDst(uint16_t col, uint16_t field, bool deferFuel) {
  return static_cast<uint16_t>((col & 0x3Fu) | ((field & 0x3Fu) << 6) | (deferFuel ? (1u << 12) : 0u));
}

inline int32_t packVcolSrc(uint16_t aCol, uint16_t aField, uint16_t bCol, uint16_t bField) {
  uint32_t bits = (static_cast<uint32_t>(aCol & 0x3Fu)) |
                  (static_cast<uint32_t>(aField & 0x3Fu) << 6) |
                  (static_cast<uint32_t>(bCol & 0x3Fu) << 16) |
                  (static_cast<uint32_t>(bField & 0x3Fu) << 22);
  return static_cast<int32_t>(bits);
}

inline bool isVcolOpcode(uint8_t op) {
  return op >= OP_VCOL_ADD_F32 && op <= OP_VCOL_ADD_F64;
}

inline int32_t packedArrayKindForElemType(llvm::StringRef elemTy) {
  auto t = elemTy.trim();
  if (t == "u8") return 1;
  if (t == "i8") return 2;
  if (t == "bool" || t == "boolean") return 3;
  if (t == "i16") return 4;
  if (t == "u16") return 5;
  if (t == "i32") return 6;
  if (t == "u32") return 7;
  if (t == "f32") return 8;
  if (t == "i64") return 9;
  if (t == "u64") return 10;
  if (t == "f64" || t == "number") return 11;
  return 0;
}

inline std::string stripGenericTypeKey(llvm::StringRef raw) {
  std::string s = stripNullish(raw);
  size_t lt = s.find('<');
  if (lt != std::string::npos) s = llvm::StringRef(s).slice(0, lt).trim().str();
  return s;
}

struct RawOp {
  uint8_t op = 0;
  uint16_t dst = 0;
  uint16_t a = 0;
  uint16_t b = 0;
  int32_t imm32 = 0;
  uint32_t start = 0;
  uint32_t end = 1;
  uint16_t debugFileId = 0xFFFF;
  uint32_t debugLine = 0;
  uint32_t debugCol = 0;
};

struct RawHandler {
  uint32_t tryStart = 0;
  uint32_t tryEnd = 0;
  uint32_t handlerPc = 0;
  bool isFinally = false;
};

struct RawTypeEntry {
  uint32_t numericTypeId = 0;
  uint8_t kind = 0; // 0=class,1=value,2=component,3=struct,4=tuple
  uint16_t scalarFields = 0;
  uint16_t refFields = 0;
  std::vector<uint32_t> vtableFnIndices;
};

struct RawFn {
  std::array<uint8_t, 32> functionId{};
  bool isExported = false;
  std::string name;
  std::array<uint8_t, 32> sigHash{};
  std::array<uint8_t, 32> effectHash{};
  std::array<uint8_t, 32> captureLayoutHash{};
  uint16_t paramCount = 0;
  uint16_t regCount = 0;
  uint64_t refRegMask = 0;
  std::array<uint8_t, 512> isNamedLocal{};
  std::vector<RawHandler> handlers;
  std::vector<RawOp> ops;
};

struct LoopTarget {
  std::vector<std::string> labels;
  std::vector<size_t> breakPatches;
  std::vector<size_t> continuePatches;
  size_t finallyDepthAtEntry = 0;
  size_t scopeDepthAtEntry = 1;
  bool canContinue = true;

  bool hasLabel(const std::string &lbl) const {
    for (const auto &l : labels) {
      if (l == lbl) return true;
    }
    return false;
  }
};

struct ActiveFinally {
  const std::vector<HirStmt> *stmts = nullptr;
  size_t scopeDepthAtTry = 1;
  uint16_t scratchMarkReg = 0xFFFF;
};

// Binary encoding, scalar conversion, math, type query & CFG verification helpers (`bc-encode-tbc.cpp`).
void pushU8(std::vector<uint8_t> &buf, uint8_t v);
void pushU16(std::vector<uint8_t> &buf, uint16_t v);
void pushU32(std::vector<uint8_t> &buf, uint32_t v);
void pushI32(std::vector<uint8_t> &buf, int32_t v);
void pushU64(std::vector<uint8_t> &buf, uint64_t v);
void pushBytes(std::vector<uint8_t> &buf, const void *p, size_t n);

int32_t flatConvScalarCode(llvm::StringRef dstType, llvm::StringRef srcType, llvm::StringRef convKind);
int32_t intWrapImmForType(llvm::StringRef t);
int mathUnaryId(llvm::StringRef op);
int mathBinaryId(llvm::StringRef op);
std::vector<llvm::StringRef> splitUnionArms(llvm::StringRef t);
bool isFloat32Or64Arm(llvm::StringRef t);
bool isInt32OrSubArm(llvm::StringRef t);
bool isSmallNumericArm(llvm::StringRef t);
bool isDynamicTypeStr(llvm::StringRef t);
bool isAllSmallNumericType(llvm::StringRef t);
bool mayContainSmallNumeric(llvm::StringRef t);
bool isTupleTypeStr(llvm::StringRef t);
bool isArrayLikeTypeStr(llvm::StringRef t);
bool isStaticPureArrayType(llvm::StringRef t);
bool mayContainArrayType(llvm::StringRef t);
bool mayBeUndefinedType(llvm::StringRef t);
bool mayBeNullishType(llvm::StringRef t);
std::string unwrapArrayElemType(llvm::StringRef rawType);
int numericTagBucket(llvm::StringRef t);
bool needsMixedNumericEq(llvm::StringRef lhsTy, llvm::StringRef rhsTy);
uint16_t parseFnSigParamCount(llvm::StringRef sig, uint16_t fallback);
uint16_t resolveCallbackArity(const HirExpr *cbExpr, const HirProgram &prog,
                              uint16_t defaultArity, uint16_t maxArity);
int32_t arrayFastKindForElemTypeBc(llvm::StringRef elemTy, const HirProgram &prog);
bool verifyCompiledFn(const RawFn &fn, uint32_t wireVer, uint32_t totalFns, uint32_t strPoolSize, std::string &errOut);

struct DodLayoutSummary {
  uint64_t byteSize = 0;
  uint64_t alignment = 1;
  uint64_t paddingBytes = 0;
  uint64_t soaCols = 0;
};

struct DodLayoutEntry {
  std::string typeName;
  std::string kind;
  DodLayoutSummary sum;
};

uint64_t alignUpU64(uint64_t value, uint64_t align);
std::pair<uint64_t, uint64_t> computeTypeSizeAlignPair(llvm::StringRef rawType, const HirProgram &prog,
                                                       std::set<std::string> &visiting);
llvm::json::Array finalizeDodLayoutsJson(std::vector<DodLayoutEntry> &entries,
                                         const HirProgram &prog,
                                         const CoroModuleInfo *coroInfo);

struct ModuleCompiler {
  const HirProgram &prog;
  const BytecodeEmitOptions &opts;
  bool isV3;

  std::vector<uint64_t> f64Pool;
  std::map<uint64_t, uint32_t> f64PoolMap;

  std::vector<std::vector<uint16_t>> strPool;
  std::map<std::vector<uint16_t>, uint32_t> strPoolMap;

  std::vector<std::string> debugFiles;
  std::map<std::string, uint16_t> debugFileMap;

  std::vector<RawTypeEntry> typeTable;
  std::map<std::string, uint32_t> typeTableIndexById;
  std::map<std::string, std::vector<std::string>> subclassesByBase;
  uint32_t nextCacheSlot = 0;

  std::map<std::string, uint32_t> staticFieldGlobalSlot;
  uint32_t totalGlobals = 0;
  std::vector<bool> fnNeedsEnvParam;

  ModuleCompiler(const HirProgram &p, const BytecodeEmitOptions &o);

  static void scanEnvAndClosuresInExpr(const HirExpr *e, uint32_t &maxDepth,
                                       std::vector<std::string> &childIds);
  static void scanEnvAndClosuresInStmt(const HirStmt &s, uint32_t &maxDepth,
                                       std::vector<std::string> &childIds);
  int32_t envHopsFromParent(const HirFunction &caller, const std::string &targetParentId) const;
  void computeTransitiveEnvParams();
  uint32_t internF64(uint64_t bits);
  uint32_t internStr(const std::vector<uint16_t> &units);
  uint32_t internStrUtf8(llvm::StringRef s);
  uint16_t internDebugFile(llvm::StringRef file);
  void buildTypeTable();
  void collectAllDescendants(const std::string &typeId,
                             std::vector<const HirTypeDecl *> &out) const;
  bool fnExpectsEnvParam(const HirFunction &fn) const;
};

struct FnCompiler {
  ModuleCompiler &mc;
  const HirFunction &fn;
  RawFn out;
  uint16_t nextReg = 0;
  uint16_t maxReg = 0;
  /// Per-register bank usage tag: 0=unused, 1=scalar-only, 2=ref-capable (prevents cross-type reuse).
  std::array<uint8_t, 512> regBankUsed{};
  /// Fine-grained scalar/vec/ref type tag (0=unused, 1=i32, 2=u32, 3=i64, 4=u64, 5=f32, 6=f64,
  /// 7=bool, 8=vec2f, 9=ref, 10=mixed) to avoid heterogeneous scalar/vec2f temp reuse under reg 160.
  std::array<uint8_t, 512> regTypeTag{};
  uint16_t parentEnvReg = 0xFFFF;
  uint16_t ownEnvReg = 0xFFFF;
  uint16_t thisReg = 0xFFFF;
  uint16_t lastDebugFileId = 0xFFFF;
  uint32_t lastDebugLine = 0;
  uint32_t lastDebugCol = 0;
  std::vector<std::map<std::string, uint16_t>> scopes;
  std::map<std::string, std::string> localTypes;
  std::set<std::string> dynInitLocals;
  std::vector<std::vector<uint16_t>> spanScopes;
  std::vector<std::vector<uint16_t>> tryOwnedSpansStack;
  std::vector<std::vector<uint16_t>> byteViewScopes;
  std::vector<std::vector<uint16_t>> tryOwnedByteViewsStack;
  std::vector<size_t> tryScopeDepthStack;
  std::vector<LoopTarget> loopStack;
  std::vector<std::string> pendingContinueLabels;
  std::vector<ActiveFinally> activeFinallyStack;
  std::string error;
  llvm::StringRef pendingArrayLitTargetType;

  struct EcsVarBinding {
    uint16_t colIdx = 0;
    std::string compTypeId;
    uint16_t chunkCtxReg = 0;
    uint16_t rowReg = 0;
  };
  std::map<std::string, EcsVarBinding> ecsBindings;

  struct InlineFrame {
    std::string calleeId;
    std::string returnType;
    uint16_t dstReg = 0;
    std::vector<size_t> returnPatches;
  };
  std::vector<InlineFrame> inlineFrames;
  std::map<std::string, uint32_t> coroLabels;
  std::vector<std::pair<size_t, std::string>> coroGotoPatches;

  FnCompiler(ModuleCompiler &m, const HirFunction &f);

  // Register, scope, env, span, numeric, array, string & binary op helpers (`bc-builder.cpp`, `bc-lower-stmt.cpp`).
  uint16_t allocReg();
  uint16_t allocScalarReg();
  uint16_t allocRefReg();
  uint16_t allocTypedReg(llvm::StringRef ty);
  uint16_t allocDynReg(llvm::StringRef ty);
  uint16_t allocContig(uint16_t count);
  void rewindTempRegs(uint16_t mark);
  void recordEmitRegBank(uint8_t op, uint16_t dst, uint16_t a);
  static bool isPureScalarHirType(llvm::StringRef ty, const HirProgram &prog);
  static bool isExprDynInPredecode(const HirExpr *e);
  static bool opMayProduceManagedRef(uint8_t op);
  uint64_t computeAccurateRefRegMask() const;
  size_t emit(uint8_t op, uint16_t dst, uint16_t a, uint16_t b, int32_t imm32, const HirSpan &sp);
  uint32_t curPc() const { return static_cast<uint32_t>(out.ops.size()); }
  void patchJump(size_t opIdx, uint32_t targetPc);
  void pushScope();
  void popScope(const HirSpan &sp = {});
  uint16_t lookupLocal(const std::string &name) const;
  void defineLocal(const std::string &name, uint16_t reg, const std::string &ty);
  uint16_t currentClosureEnvReg() const;
  uint16_t resolveEnvRegForCallee(const HirFunction &calleeFn, const HirSpan &sp);
  void emitEnvRead(uint16_t dst, int32_t envDepth, int32_t envSlot, const HirSpan &sp);
  void emitEnvWrite(uint16_t valReg, int32_t envDepth, int32_t envSlot, const HirSpan &sp);
  void emitCloneOwnEnv(const HirSpan &sp);
  std::vector<size_t> emitLogicalAssignSkipCheck(const std::string &op, uint16_t curReg, const HirSpan &sp);
  void emitValueCloneIfNeeded(uint16_t dst, uint16_t src, const std::string &type,
                              const HirExpr *srcExpr, const HirSpan &sp);
  void emitIntTagWrapIfNeeded(uint16_t reg, llvm::StringRef type, const HirSpan &sp);
  void emitSubIntWrapIfNeeded(uint16_t reg, llvm::StringRef type, const HirSpan &sp);
  void emitReleaseSpansList(const std::vector<uint16_t> &regs, const HirSpan &sp);
  void emitReleaseByteViewsList(const std::vector<uint16_t> &regs, const HirSpan &sp);
  void emitReleaseSpansDownTo(size_t targetScopeDepth, const HirSpan &sp);
  void emitSpanReleases(const HirSpan &sp);
  std::pair<size_t, size_t> emitOptNullCheck(uint16_t recvReg, const HirSpan &sp);
  void finishOptNullCheck(uint16_t dst, std::pair<size_t, size_t> brs, const HirSpan &sp);
  void emitStringIndexBoundsChecked(uint16_t dst, uint16_t strReg, uint16_t idxReg, const HirSpan &sp);
  void emitToF64Reg(uint16_t dst, uint16_t src, const HirSpan &sp);
  void emitIsRuntimeNumber(uint16_t dstBool, uint16_t reg, const HirSpan &sp);
  void emitStrictEqNumericSafe(uint16_t dst, uint16_t lReg, uint16_t rReg,
                               llvm::StringRef lhsType, llvm::StringRef rhsType,
                               bool isNeq, bool sameValueZero, const HirSpan &sp);
  void emitArrayPushVal(uint16_t outLenReg, uint16_t arrReg, uint16_t valReg, const HirSpan &sp);
  void emitArrayCopyInto(uint16_t dstArr, uint16_t srcArr, const HirSpan &sp);
  void emitIsRuntimeArray(uint16_t dstBool, uint16_t reg, const HirSpan &sp);
  void emitClampArrIndex(uint16_t outIdx, uint16_t rawVal, llvm::StringRef rawType,
                         uint16_t lenReg, uint16_t defaultReg, const HirSpan &sp);
  void emitClampStrPos(uint16_t outIdx, uint16_t rawVal, llvm::StringRef rawType,
                       uint16_t lenReg, uint16_t defaultReg, const HirSpan &sp);
  void emitInvokeCallbackReg(uint16_t outReg, uint16_t cbReg, uint16_t cbArity,
                             const std::vector<uint16_t> &availArgs, const HirSpan &sp);
  void emitStrIndexOfImpl(uint16_t dst, uint16_t sReg, uint16_t qReg, uint16_t startReg,
                          bool isIncludes, bool isLast, const HirSpan &sp);
  void emitBinaryOp(uint16_t dst, llvm::StringRef op, llvm::StringRef resType,
                    llvm::StringRef lhsType, llvm::StringRef rhsType,
                    uint16_t lReg, uint16_t rReg, const HirSpan &sp);

  // Expression lowering (`bc-lower-expr.cpp`, `bc-lower-array.cpp`, `bc-lower-builtins.cpp`).
  uint16_t compileExpr(const HirExpr *e, uint16_t preferredDst = 0xFFFF);
  uint16_t compileStrOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp);
  uint16_t compileArrOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp);
  uint16_t compileMapOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp);
  uint16_t compileSetOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp);
  uint16_t compileMathOpExpr(const HirExpr *e, uint16_t dst, const HirSpan &sp);
  uint16_t compileBuiltinAssertNever(uint16_t dst, const HirSpan &sp);

  // Statement & function lowering (`bc-lower-stmt.cpp`, `bc-lower-calls.cpp`).
  void emitStoreToLValue(const HirExpr *lhs, uint16_t valReg, const HirSpan &sp);
  void runFinallyDownTo(size_t targetDepth, const HirSpan &sp);
  static bool isLoopStmtKind(llvm::StringRef k);
  static bool wrapsLoopChain(const HirStmt &s);
  std::vector<std::string> takeLoopLabels(const std::string &ownLabel);
  bool tryCompileEcsForQueryVectorized(const HirStmt &s, uint16_t chunkCtxReg, const HirSpan &sp);
  void compileStmt(const HirStmt &s);
  void compileStmts(const std::vector<HirStmt> &stmts);
  bool compile();
};

bool emitUnifiedBytecodeImpl(const HirProgram &prog, const VerifiedEffects &effects,
                             const BytecodeEmitOptions &opts, BytecodeEmitResult &out,
                             std::string &errorOut);

} // namespace tsfg::unified::bc
