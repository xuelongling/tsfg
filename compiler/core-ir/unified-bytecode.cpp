// SPDX-License-Identifier: MIT
#include "unified-bytecode.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <functional>
#include <map>
#include <set>

namespace tsfg::unified {

namespace {

// Exact TSFGR05B opcodes (v1/v2: 0..105, v3: 106..153).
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

  // --- v3 opcodes (106..153) ---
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
};

struct RawOp {
  uint8_t op = 0;
  uint16_t dst = 0;
  uint16_t a = 0;
  uint16_t b = 0;
  int32_t imm32 = 0;
  uint32_t start = 0;
  uint32_t end = 1;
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
  std::vector<RawHandler> handlers;
  std::vector<RawOp> ops;
};

void pushU8(std::vector<uint8_t> &buf, uint8_t v) { buf.push_back(v); }
void pushU16(std::vector<uint8_t> &buf, uint16_t v) {
  buf.push_back(static_cast<uint8_t>(v & 0xFF));
  buf.push_back(static_cast<uint8_t>((v >> 8) & 0xFF));
}
void pushU32(std::vector<uint8_t> &buf, uint32_t v) {
  for (int i = 0; i < 4; ++i) buf.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFF));
}
void pushI32(std::vector<uint8_t> &buf, int32_t v) { pushU32(buf, static_cast<uint32_t>(v)); }
void pushU64(std::vector<uint8_t> &buf, uint64_t v) {
  for (int i = 0; i < 8; ++i) buf.push_back(static_cast<uint8_t>((v >> (i * 8)) & 0xFF));
}
void pushBytes(std::vector<uint8_t> &buf, const void *p, size_t n) {
  const auto *b = static_cast<const uint8_t *>(p);
  buf.insert(buf.end(), b, b + n);
}

int32_t flatConvScalarCode(llvm::StringRef dstType, llvm::StringRef srcType, llvm::StringRef convKind) {
  // Exact flat `ConvCode` enum matching `runtime/tsfg-bytecode.zig:112-139` (0..25).
  if (convKind == "wrap") {
    if (dstType == "i8") return 10;
    if (dstType == "i16") return 11;
    if (dstType == "i32") return 12;
    if (dstType == "i64" || dstType == "isize") return 13;
    if (dstType == "u8") return 14;
    if (dstType == "u16") return 15;
    if (dstType == "u32") return 16;
    if (dstType == "u64" || dstType == "usize") return 17;
    return 12;
  }
  if (convKind == "reinterpret") {
    if (srcType == "f32" && dstType == "u32") return 18;
    if (srcType == "u32" && dstType == "f32") return 19;
    if (srcType == "f64" && dstType == "u64") return 20;
    if (srcType == "u64" && dstType == "f64") return 21;
    if (srcType == "f32" && dstType == "i32") return 22;
    if (srcType == "i32" && dstType == "f32") return 23;
    if (srcType == "f64" && dstType == "i64") return 24;
    if (srcType == "i64" && dstType == "f64") return 25;
    if (dstType == "u32") return 18;
    if (dstType == "f32") return (srcType == "i32") ? 23 : 19;
    if (dstType == "u64") return 20;
    if (dstType == "f64") return (srcType == "i64") ? 25 : 21;
    if (dstType == "i32") return 22;
    if (dstType == "i64") return 24;
    return 18;
  }
  // Checked conversions (0..9)
  if (dstType == "i8") return 0;
  if (dstType == "i16") return 1;
  if (dstType == "i32") return 2;
  if (dstType == "i64" || dstType == "isize") return 3;
  if (dstType == "u8") return 4;
  if (dstType == "u16") return 5;
  if (dstType == "u32") return 6;
  if (dstType == "u64" || dstType == "usize") return 7;
  if (dstType == "f32") return 8;
  return 9; // checked_to_f64
}

int mathUnaryId(llvm::StringRef op) {
  if (op == "abs") return 0;
  if (op == "floor") return 1;
  if (op == "ceil") return 2;
  if (op == "round") return 3;
  if (op == "trunc") return 4;
  if (op == "sqrt") return 5;
  if (op == "sin") return 6;
  if (op == "cos") return 7;
  if (op == "tan") return 8;
  if (op == "exp") return 9;
  if (op == "log") return 10;
  if (op == "clz32") return 11;
  if (op == "isNaN" || op == "Number.isNaN") return 12;
  if (op == "isFinite" || op == "Number.isFinite") return 13;
  if (op == "Number.isInteger") return 14;
  return -1;
}

int mathBinaryId(llvm::StringRef op) {
  if (op == "min") return 0;
  if (op == "max") return 1;
  if (op == "pow") return 2;
  if (op == "atan2") return 3;
  if (op == "imul") return 4;
  return -1;
}

int32_t intWrapImmForType(llvm::StringRef t) {
  if (t == "i8") return 8;
  if (t == "u8") return -8;
  if (t == "i16") return 16;
  if (t == "u16") return -16;
  return 0;
}

std::vector<llvm::StringRef> splitUnionArms(llvm::StringRef t) {
  std::vector<llvm::StringRef> out;
  int depth = 0;
  size_t start = 0;
  for (size_t i = 0; i <= t.size(); ++i) {
    if (i < t.size()) {
      char c = t[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>') {
        if (!(i > 0 && t[i - 1] == '-')) depth--;
      } else if (c == ')' || c == ']') depth--;
      else if (c == '|' && depth == 0) {
        auto part = t.slice(start, i).trim();
        if (!part.empty()) out.push_back(part);
        start = i + 1;
      }
    } else {
      auto part = t.slice(start, i).trim();
      if (!part.empty()) out.push_back(part);
    }
  }
  return out;
}

bool isFloat32Or64Arm(llvm::StringRef t) {
  return t == "f64" || t == "number" || t == "f32" || t == "f16";
}

bool isInt32OrSubArm(llvm::StringRef t) {
  return t == "i32" || t == "i16" || t == "i8" || t == "u32" || t == "u16" || t == "u8";
}

bool isSmallNumericArm(llvm::StringRef t) {
  return isFloat32Or64Arm(t) || isInt32OrSubArm(t);
}

bool isDynamicTypeStr(llvm::StringRef t) {
  return t.empty() || t == "unknown" || t == "any";
}

bool isAllSmallNumericType(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return false;
  auto arms = splitUnionArms(t);
  if (arms.empty()) return false;
  for (auto a : arms) {
    if (!isSmallNumericArm(a)) return false;
  }
  return true;
}

bool mayContainSmallNumeric(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return true;
  for (auto a : splitUnionArms(t)) {
    if (isSmallNumericArm(a) || isDynamicTypeStr(a)) return true;
  }
  return false;
}

bool isTupleTypeStr(llvm::StringRef t) {
  t.consume_front("ro:");
  return t.starts_with("[") && t.ends_with("]");
}

bool isArrayLikeTypeStr(llvm::StringRef t) {
  t.consume_front("ro:");
  return isArrayType(t) || isTupleTypeStr(t);
}

bool isStaticPureArrayType(llvm::StringRef t) {
  if (isDynamicTypeStr(t) || isUnionType(t)) return false;
  return isArrayLikeTypeStr(t);
}

bool mayContainArrayType(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return true;
  for (auto a : splitUnionArms(t)) {
    if (isArrayLikeTypeStr(a) || isDynamicTypeStr(a)) return true;
  }
  return false;
}

bool mayBeUndefinedType(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return true;
  for (auto a : splitUnionArms(t)) {
    if (a == "undefined" || a == "void" || isDynamicTypeStr(a)) return true;
  }
  return false;
}

bool mayBeNullishType(llvm::StringRef t) {
  if (isDynamicTypeStr(t)) return true;
  for (auto a : splitUnionArms(t)) {
    if (a == "undefined" || a == "null" || a == "void" || isDynamicTypeStr(a)) return true;
  }
  return false;
}

std::string unwrapArrayElemType(llvm::StringRef rawType) {
  std::string s = stripNullish(rawType);
  llvm::StringRef t = s;
  t.consume_front("ro:");
  if (t.starts_with("Array<") && t.ends_with(">")) return t.slice(6, t.size() - 1).str();
  if (t.starts_with("ReadonlyArray<") && t.ends_with(">")) return t.slice(14, t.size() - 1).str();
  if (t.ends_with("[]")) return t.drop_back(2).str();
  return "";
}

int numericTagBucket(llvm::StringRef t) {
  if (t == "i32" || t == "i16" || t == "i8") return 1;
  if (t == "u32" || t == "u16" || t == "u8") return 2;
  if (t == "f32" || t == "f16") return 3;
  if (t == "f64" || t == "number") return 4;
  return 0;
}

bool needsMixedNumericEq(llvm::StringRef lhsTy, llvm::StringRef rhsTy) {
  if (!mayContainSmallNumeric(lhsTy) || !mayContainSmallNumeric(rhsTy)) return false;
  if (!isDynamicTypeStr(lhsTy) && !isUnionType(lhsTy) &&
      !isDynamicTypeStr(rhsTy) && !isUnionType(rhsTy)) {
    int lb = numericTagBucket(lhsTy);
    int rb = numericTagBucket(rhsTy);
    if (lb != 0 && lb == rb) return false;
  }
  return true;
}

uint16_t parseFnSigParamCount(llvm::StringRef sig, uint16_t fallback) {
  sig = sig.trim();
  if (sig.starts_with("fn(")) {
    int depth = 0;
    size_t closeIdx = llvm::StringRef::npos;
    for (size_t i = 2; i < sig.size(); ++i) {
      char c = sig[i];
      if (c == '<' || c == '(' || c == '[') depth++;
      else if (c == '>') {
        if (!(i > 0 && sig[i - 1] == '-')) depth--;
      } else if (c == ')' || c == ']') {
        depth--;
        if (depth == 0 && c == ')') {
          closeIdx = i;
          break;
        }
      }
    }
    if (closeIdx != llvm::StringRef::npos) {
      llvm::StringRef inner = sig.slice(3, closeIdx).trim();
      if (inner.empty()) return 0;
      uint16_t count = 1;
      int d = 0;
      for (size_t i = 0; i < inner.size(); ++i) {
        char c = inner[i];
        if (c == '<' || c == '(' || c == '[') d++;
        else if (c == '>') {
          if (!(i > 0 && inner[i - 1] == '-')) d--;
        } else if (c == ')' || c == ']') d--;
        else if (c == ',' && d == 0) count++;
      }
      return count;
    }
  }
  return fallback;
}

uint16_t resolveCallbackArity(const HirExpr *cbExpr, const HirProgram &prog,
                              uint16_t defaultArity, uint16_t maxArity) {
  uint16_t arity = defaultArity;
  if (cbExpr) {
    if ((cbExpr->kind == "closure" || cbExpr->kind == "fn_ref") && !cbExpr->target.empty()) {
      if (const auto *tfn = prog.findFunction(cbExpr->target)) {
        arity = static_cast<uint16_t>(tfn->params.size());
      }
    } else if (!cbExpr->type.empty()) {
      std::string stripped = stripNullish(cbExpr->type);
      arity = parseFnSigParamCount(stripped, defaultArity);
    }
  }
  return std::min<uint16_t>(arity, maxArity);
}

// Strict fuel-stripped CFG verifier matching `tsfg-bytecode.zig` soundness rules!
bool verifyCompiledFn(const RawFn &fn, uint32_t wireVer, uint32_t totalFns, std::string &errOut) {
  if (fn.ops.empty()) {
    errOut = "[unified-bc-verify] function '" + fn.name + "' has zero instructions";
    return false;
  }
  if (fn.ops[0].op != OP_FUEL || fn.ops[0].a != 1) {
    errOut = "[unified-bc-verify] function '" + fn.name + "' missing entry fuel at PC 0";
    return false;
  }
  if (fn.regCount == 0 || fn.regCount > 512) {
    errOut = "[unified-bc-verify] function '" + fn.name + "' register count out of bounds: " + std::to_string(fn.regCount);
    return false;
  }
  const uint8_t maxOp = (wireVer >= 3) ? 159 : 105;
  const uint32_t n = static_cast<uint32_t>(fn.ops.size());
  for (uint32_t pc = 0; pc < n; ++pc) {
    const auto &ins = fn.ops[pc];
    if (ins.op > maxOp) {
      errOut = "[unified-bc-verify] function '" + fn.name + "' opcode " + std::to_string(ins.op) +
               " exceeds wire version " + std::to_string(wireVer);
      return false;
    }
    if (ins.op == OP_CONV_SCALAR && (ins.imm32 < 0 || ins.imm32 > 25)) {
      errOut = "[unified-bc-verify] function '" + fn.name + "' conv_scalar ConvCode out of 0..25 range: " +
               std::to_string(ins.imm32);
      return false;
    }
    if (ins.op == OP_BR || ins.op == OP_COND_BR) {
      if (ins.imm32 < 0 || static_cast<uint32_t>(ins.imm32) >= n) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid jump target at pc=" + std::to_string(pc);
        return false;
      }
    }
    if (ins.op == OP_CALL_DIRECT || ins.op == OP_CALL_METHOD || ins.op == OP_CALL_HOT) {
      if (ins.imm32 < 0 || static_cast<uint32_t>(ins.imm32) >= totalFns) {
        errOut = "[unified-bc-verify] function '" + fn.name + "' invalid call target at pc=" + std::to_string(pc);
        return false;
      }
    }
  }
  uint8_t lastOp = fn.ops.back().op;
  if (lastOp != OP_RET && lastOp != OP_THROW_EXC && lastOp != OP_UNREACHABLE_TRAP && lastOp != OP_BR) {
    errOut = "[unified-bc-verify] function '" + fn.name + "' is unterminated";
    return false;
  }
  for (const auto &h : fn.handlers) {
    if (h.tryStart >= h.tryEnd || h.tryEnd > n || h.handlerPc >= n) {
      errOut = "[unified-bc-verify] function '" + fn.name + "' invalid exception handler bounds";
      return false;
    }
  }

  // Fuel-stripped 3-color DFS cycle check (rejects ANY cycle lacking an OP_FUEL instruction!).
  std::vector<uint8_t> color(n, 0); // 0=unvisited, 1=visiting, 2=done
  std::vector<std::pair<uint32_t, uint32_t>> stack;
  for (uint32_t start = 0; start < n; ++start) {
    if (color[start] != 0 || fn.ops[start].op == OP_FUEL) continue;
    stack.push_back({start, 0});
    color[start] = 1;
    while (!stack.empty()) {
      auto &[u, step] = stack.back();
      const auto &ins = fn.ops[u];
      uint32_t succs[2];
      uint32_t sc = 0;
      if (ins.op == OP_RET || ins.op == OP_THROW_EXC || ins.op == OP_UNREACHABLE_TRAP) {
        sc = 0;
      } else if (ins.op == OP_BR) {
        succs[sc++] = static_cast<uint32_t>(ins.imm32);
      } else if (ins.op == OP_COND_BR) {
        succs[sc++] = static_cast<uint32_t>(ins.imm32);
        if (u + 1 < n) succs[sc++] = u + 1;
      } else {
        if (u + 1 < n) succs[sc++] = u + 1;
      }
      if (step < sc) {
        uint32_t v = succs[step++];
        if (fn.ops[v].op == OP_FUEL) continue; // fuel edge cuts cycles!
        if (color[v] == 1) {
          errOut = "[unified-bc-verify] function '" + fn.name + "' contains unmetered CFG cycle at pc=" + std::to_string(v);
          return false;
        }
        if (color[v] == 0) {
          color[v] = 1;
          stack.push_back({v, 0});
        }
      } else {
        color[u] = 2;
        stack.pop_back();
      }
    }
  }
  return true;
}

struct ModuleCompiler {
  const HirProgram &prog;
  const BytecodeEmitOptions &opts;
  bool isV3;

  std::vector<uint64_t> f64Pool;
  std::map<uint64_t, uint32_t> f64PoolMap;

  std::vector<std::vector<uint16_t>> strPool;
  std::map<std::vector<uint16_t>, uint32_t> strPoolMap;

  // Derived type metadata
  std::vector<RawTypeEntry> typeTable;
  std::map<std::string, uint32_t> typeTableIndexById;
  std::map<std::string, std::vector<std::string>> subclassesByBase;
  uint32_t nextCacheSlot = 0;

  // Map static class field "typeId#fieldName" -> global slot
  std::map<std::string, uint32_t> staticFieldGlobalSlot;
  uint32_t totalGlobals = 0;
  std::vector<bool> fnNeedsEnvParam;

  static void scanEnvAndClosuresInExpr(const HirExpr *e, uint32_t &maxDepth,
                                       std::vector<std::string> &childIds) {
    if (!e) return;
    if (e->kind == "env_var" && e->envDepth > 0) {
      maxDepth = std::max<uint32_t>(maxDepth, static_cast<uint32_t>(e->envDepth));
    }
    if ((e->kind == "closure" || e->kind == "fn_ref" || e->kind == "call") && !e->target.empty()) {
      childIds.push_back(e->target);
    }
    scanEnvAndClosuresInExpr(e->left.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->right.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->cond.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->thenExpr.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->elseExpr.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(e->receiver.get(), maxDepth, childIds);
    for (const auto &a : e->args) scanEnvAndClosuresInExpr(a.get(), maxDepth, childIds);
    for (const auto &p : e->props) scanEnvAndClosuresInExpr(p.value.get(), maxDepth, childIds);
  }

  static void scanEnvAndClosuresInStmt(const HirStmt &s, uint32_t &maxDepth,
                                       std::vector<std::string> &childIds) {
    scanEnvAndClosuresInExpr(s.expr.get(), maxDepth, childIds);
    if (s.init) scanEnvAndClosuresInStmt(*s.init, maxDepth, childIds);
    scanEnvAndClosuresInExpr(s.cond.get(), maxDepth, childIds);
    scanEnvAndClosuresInExpr(s.update.get(), maxDepth, childIds);
    for (const auto &st : s.thenStmts) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    for (const auto &st : s.elseStmts) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    for (const auto &st : s.body) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    for (const auto &cs : s.cases) {
      scanEnvAndClosuresInExpr(cs.test.get(), maxDepth, childIds);
      for (const auto &st : cs.body) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    }
    for (const auto &st : s.catchBody) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
    for (const auto &st : s.finallyBody) scanEnvAndClosuresInStmt(st, maxDepth, childIds);
  }

  int32_t envHopsFromParent(const HirFunction &caller, const std::string &targetParentId) const {
    if (targetParentId.empty()) return -1;
    int32_t hops = 0;
    std::string cur = caller.parentFnId;
    while (!cur.empty()) {
      if (cur == targetParentId) return hops;
      auto cit = prog.fnIndexById.find(cur);
      if (cit == prog.fnIndexById.end()) return -1;
      const HirFunction &cf = prog.functions[cit->second];
      if (cf.needsEnv) hops++;
      cur = cf.parentFnId;
    }
    return -1;
  }

  void computeTransitiveEnvParams() {
    const size_t n = prog.functions.size();
    std::vector<uint32_t> maxOuterDepth(n, 0);
    std::vector<std::vector<size_t>> refs(n);
    for (size_t i = 0; i < n; ++i) {
      const auto &fn = prog.functions[i];
      if (!fn.captures.empty()) maxOuterDepth[i] = 1;
      std::vector<std::string> childIds;
      for (const auto &st : fn.body) scanEnvAndClosuresInStmt(st, maxOuterDepth[i], childIds);
      for (const auto &cid : childIds) {
        auto it = prog.fnIndexById.find(cid);
        if (it != prog.fnIndexById.end()) refs[i].push_back(it->second);
      }
      if (!fn.parentFnId.empty()) {
        auto pit = prog.fnIndexById.find(fn.parentFnId);
        if (pit != prog.fnIndexById.end()) refs[pit->second].push_back(i);
      }
    }
    bool changed = true;
    while (changed) {
      changed = false;
      for (size_t i = 0; i < n; ++i) {
        const auto &caller = prog.functions[i];
        for (size_t c : refs[i]) {
          if (maxOuterDepth[c] == 0) continue;
          const auto &target = prog.functions[c];
          uint32_t needed = 0;
          if (target.parentFnId == caller.id) {
            needed = caller.needsEnv ? (maxOuterDepth[c] - 1u) : maxOuterDepth[c];
          } else {
            int32_t hops = envHopsFromParent(caller, target.parentFnId);
            if (hops < 0) continue;
            needed = static_cast<uint32_t>(hops) + maxOuterDepth[c];
            if (needed > n) needed = static_cast<uint32_t>(n);
          }
          if (needed > maxOuterDepth[i]) {
            maxOuterDepth[i] = needed;
            changed = true;
          }
        }
      }
    }
    fnNeedsEnvParam.assign(n, false);
    for (size_t i = 0; i < n; ++i) fnNeedsEnvParam[i] = (maxOuterDepth[i] >= 1u);
  }

  ModuleCompiler(const HirProgram &p, const BytecodeEmitOptions &o)
      : prog(p), opts(o), isV3(o.wireVersion >= 3) {
    totalGlobals = static_cast<uint32_t>(prog.globals.size());
    for (const auto &g : prog.globals) {
      if (static_cast<uint32_t>(g.slotIndex + 1) > totalGlobals) {
        totalGlobals = static_cast<uint32_t>(g.slotIndex + 1);
      }
    }
    for (const auto &td : prog.types) {
      if (!td.baseClass.empty()) {
        subclassesByBase[td.baseClass].push_back(td.id);
      }
      for (const auto &sf : td.staticFields) {
        staticFieldGlobalSlot[td.id + "#" + sf.name] = totalGlobals++;
      }
    }
    buildTypeTable();
    computeTransitiveEnvParams();
  }

  uint32_t internF64(uint64_t bits) {
    auto it = f64PoolMap.find(bits);
    if (it != f64PoolMap.end()) return it->second;
    uint32_t idx = static_cast<uint32_t>(f64Pool.size());
    f64Pool.push_back(bits);
    f64PoolMap[bits] = idx;
    return idx;
  }

  uint32_t internStr(const std::vector<uint16_t> &units) {
    auto it = strPoolMap.find(units);
    if (it != strPoolMap.end()) return it->second;
    uint32_t idx = static_cast<uint32_t>(strPool.size());
    strPool.push_back(units);
    strPoolMap[units] = idx;
    return idx;
  }

  uint32_t internStrUtf8(llvm::StringRef s) { return internStr(utf8ToUtf16(s)); }

  void buildTypeTable() {
    for (const auto &td : prog.types) {
      RawTypeEntry te;
      te.numericTypeId = static_cast<uint32_t>(td.numericTypeId);
      if (td.kind == "class") te.kind = 0;
      else if (td.kind == "value") te.kind = 1;
      else if (td.kind == "component") te.kind = 2;
      else if (td.kind == "tuple") te.kind = 4;
      else te.kind = 3;

      uint16_t maxFieldCount = static_cast<uint16_t>(td.fields.size());
      for (const auto &f : td.fields) {
        if (static_cast<uint16_t>(f.index + 1) > maxFieldCount) {
          maxFieldCount = static_cast<uint16_t>(f.index + 1);
        }
      }
      uint16_t scalarCount = 0;
      uint16_t refCount = 0;
      for (const auto &f : td.fields) {
        if (isManagedRefType(f.type, prog)) refCount++;
        else scalarCount++;
      }
      if (scalarCount + refCount < maxFieldCount) {
        scalarCount = maxFieldCount - refCount;
      }
      if (scalarCount + refCount == 0) scalarCount = 1;
      te.scalarFields = scalarCount;
      te.refFields = refCount;

      int maxSlot = -1;
      for (const auto &m : td.methods) {
        if (m.kind == "method" && m.vtableSlot > maxSlot) maxSlot = m.vtableSlot;
      }
      if (maxSlot >= 0) {
        te.vtableFnIndices.assign(static_cast<size_t>(maxSlot + 1), 0xFFFFFFFFu);
        for (const auto &m : td.methods) {
          if (m.kind != "method" || m.vtableSlot < 0) continue;
          auto fit = prog.fnIndexById.find(m.functionId);
          if (fit != prog.fnIndexById.end()) {
            te.vtableFnIndices[static_cast<size_t>(m.vtableSlot)] = static_cast<uint32_t>(fit->second);
          }
        }
      }
      typeTableIndexById[td.id] = static_cast<uint32_t>(typeTable.size());
      typeTable.push_back(std::move(te));
    }
  }

  void collectAllDescendants(const std::string &typeId, std::vector<const HirTypeDecl *> &out) const {
    if (const auto *td = prog.findType(typeId)) out.push_back(td);
    auto it = subclassesByBase.find(typeId);
    if (it != subclassesByBase.end()) {
      for (const auto &subId : it->second) collectAllDescendants(subId, out);
    }
  }

  bool fnExpectsEnvParam(const HirFunction &fn) const {
    auto it = prog.fnIndexById.find(fn.id);
    if (it != prog.fnIndexById.end() && it->second < fnNeedsEnvParam.size()) {
      return fnNeedsEnvParam[it->second];
    }
    return !fn.captures.empty();
  }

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
  };

  struct FnCompiler {
    ModuleCompiler &mc;
    const HirFunction &fn;
    RawFn out;
    uint16_t nextReg = 0;
    uint16_t maxReg = 0;
    uint16_t parentEnvReg = 0xFFFF;
    uint16_t ownEnvReg = 0xFFFF;
    uint16_t thisReg = 0xFFFF;
    std::vector<std::map<std::string, uint16_t>> scopes;
    std::map<std::string, std::string> localTypes;
    std::vector<std::vector<uint16_t>> spanScopes;
    std::vector<std::vector<uint16_t>> tryOwnedSpansStack;
    std::vector<size_t> tryScopeDepthStack;
    std::vector<LoopTarget> loopStack;
    std::vector<std::string> pendingContinueLabels;
    std::vector<ActiveFinally> activeFinallyStack;
    std::string error;

    // ECS query binding context: localVarName -> { colIdx, componentTypeId }
    struct EcsVarBinding {
      uint16_t colIdx = 0;
      std::string compTypeId;
      uint16_t chunkCtxReg = 0;
      uint16_t rowReg = 0;
    };
    std::map<std::string, EcsVarBinding> ecsBindings;

    FnCompiler(ModuleCompiler &m, const HirFunction &f) : mc(m), fn(f) {
      out.functionId = digestOrHash32(f.id);
      out.isExported = f.exported;
      out.name = f.name;
      out.sigHash = digestOrHash32(f.signatureHash.empty() ? f.signatureKey : f.signatureHash);
      out.effectHash = digestOrHash32(f.effectHash.empty() ? f.id + ":eff" : f.effectHash);
      out.captureLayoutHash = digestOrHash32(f.captureLayoutHash.empty() ? f.id + ":cap" : f.captureLayoutHash);
      scopes.emplace_back();
      spanScopes.emplace_back();
    }

    uint16_t allocReg() {
      if (nextReg >= 510) {
        error = "[unified-bc-regs] register limit (512) exceeded in function '" + fn.name + "'";
        return 510;
      }
      uint16_t r = nextReg++;
      if (nextReg > maxReg) maxReg = nextReg;
      return r;
    }

    uint16_t allocContig(uint16_t count) {
      if (count == 0) return nextReg;
      if (nextReg + count >= 510) {
        error = "[unified-bc-regs] register limit (512) exceeded in function '" + fn.name + "'";
        return 0;
      }
      uint16_t base = nextReg;
      nextReg += count;
      if (nextReg > maxReg) maxReg = nextReg;
      return base;
    }

    size_t emit(uint8_t op, uint16_t dst, uint16_t a, uint16_t b, int32_t imm32, const HirSpan &sp) {
      RawOp ro;
      ro.op = op;
      ro.dst = dst;
      ro.a = a;
      ro.b = b;
      ro.imm32 = imm32;
      ro.start = sp.start >= 0 ? static_cast<uint32_t>(sp.start) : 0;
      ro.end = (sp.end > sp.start) ? static_cast<uint32_t>(sp.end) : ro.start + 1;
      size_t idx = out.ops.size();
      out.ops.push_back(ro);
      return idx;
    }

    uint32_t curPc() const { return static_cast<uint32_t>(out.ops.size()); }

    void patchJump(size_t opIdx, uint32_t targetPc) {
      out.ops[opIdx].imm32 = static_cast<int32_t>(targetPc);
    }

    void pushScope() {
      scopes.emplace_back();
      spanScopes.emplace_back();
    }
    void popScope(const HirSpan &sp = {}) {
      if (spanScopes.size() > 1) {
        emitReleaseSpansList(spanScopes.back(), sp);
        spanScopes.pop_back();
      }
      if (scopes.size() > 1) scopes.pop_back();
    }

    uint16_t lookupLocal(const std::string &name) const {
      for (auto it = scopes.rbegin(); it != scopes.rend(); ++it) {
        auto f = it->find(name);
        if (f != it->end()) return f->second;
      }
      return 0xFFFF;
    }

    void defineLocal(const std::string &name, uint16_t reg, const std::string &ty) {
      scopes.back()[name] = reg;
      localTypes[name] = ty;
    }

    uint16_t currentClosureEnvReg() const {
      if (ownEnvReg != 0xFFFF) return ownEnvReg;
      return parentEnvReg;
    }

    uint16_t resolveEnvRegForCallee(const HirFunction &calleeFn, const HirSpan &sp) {
      if (!mc.fnExpectsEnvParam(calleeFn)) return 0xFFFF;
      if (calleeFn.parentFnId == fn.id) {
        return currentClosureEnvReg();
      }
      if (parentEnvReg == 0xFFFF) return currentClosureEnvReg();
      uint16_t cur = parentEnvReg;
      int32_t hops = mc.envHopsFromParent(fn, calleeFn.parentFnId);
      if (mc.isV3) {
        if (hops > 0) {
          uint16_t next = allocReg();
          emit(OP_ENV_GET, next, cur, static_cast<uint16_t>(hops), -1, sp);
          cur = next;
        }
      } else {
        for (int32_t h = 0; h < hops; ++h) {
          uint16_t next = allocReg();
          emit(OP_FIELD_GET, next, cur, 0, static_cast<int32_t>(mc.nextCacheSlot++), sp);
          cur = next;
        }
      }
      return cur;
    }

    void emitEnvRead(uint16_t dst, int32_t envDepth, int32_t envSlot, const HirSpan &sp) {
      if (mc.isV3) {
        if (envDepth == 0) {
          emit(OP_ENV_GET, dst, ownEnvReg, 0, envSlot, sp);
        } else {
          emit(OP_ENV_GET, dst, parentEnvReg, static_cast<uint16_t>(envDepth - 1), envSlot, sp);
        }
        return;
      }
      // v2 compatibility: env is an object with parent at field 0, slots at field 1 + slotIdx
      uint16_t cur = (envDepth == 0) ? ownEnvReg : parentEnvReg;
      for (int32_t hop = 1; hop < envDepth; ++hop) {
        uint16_t next = allocReg();
        emit(OP_FIELD_GET, next, cur, 0, static_cast<int32_t>(mc.nextCacheSlot++), sp);
        cur = next;
      }
      emit(OP_FIELD_GET, dst, cur, static_cast<uint16_t>(1 + envSlot), static_cast<int32_t>(mc.nextCacheSlot++), sp);
    }

    void emitEnvWrite(uint16_t valReg, int32_t envDepth, int32_t envSlot, const HirSpan &sp) {
      if (mc.isV3) {
        if (envDepth == 0) {
          emit(OP_ENV_SET, valReg, ownEnvReg, 0, envSlot, sp);
        } else {
          emit(OP_ENV_SET, valReg, parentEnvReg, static_cast<uint16_t>(envDepth - 1), envSlot, sp);
        }
        return;
      }
      uint16_t cur = (envDepth == 0) ? ownEnvReg : parentEnvReg;
      for (int32_t hop = 1; hop < envDepth; ++hop) {
        uint16_t next = allocReg();
        emit(OP_FIELD_GET, next, cur, 0, static_cast<int32_t>(mc.nextCacheSlot++), sp);
        cur = next;
      }
      emit(OP_FIELD_SET, valReg, cur, static_cast<uint16_t>(1 + envSlot), static_cast<int32_t>(mc.nextCacheSlot++), sp);
    }

    void emitCloneOwnEnv(const HirSpan &sp) {
      if (ownEnvReg == 0xFFFF) return;
      uint16_t slotCount = static_cast<uint16_t>(std::max<size_t>(1, fn.ownEnvSlots.size()));
      uint16_t newEnv = allocReg();
      if (mc.isV3) {
        emit(OP_ENV_NEW, newEnv, slotCount, parentEnvReg != 0xFFFF ? parentEnvReg : 0, parentEnvReg != 0xFFFF ? 1 : 0, sp);
      } else {
        emit(OP_NEW_OBJ, newEnv, static_cast<uint16_t>(slotCount + 1), static_cast<uint16_t>(slotCount + 1), 0, sp);
        if (parentEnvReg != 0xFFFF) {
          emit(OP_FIELD_SET, parentEnvReg, newEnv, 0, static_cast<int32_t>(mc.nextCacheSlot++), sp);
        }
      }
      uint16_t tmp = allocReg();
      for (uint16_t k = 0; k < static_cast<uint16_t>(fn.ownEnvSlots.size()); ++k) {
        emitEnvRead(tmp, 0, k, sp);
        if (mc.isV3) {
          emit(OP_ENV_SET, tmp, newEnv, 0, k, sp);
        } else {
          emit(OP_FIELD_SET, tmp, newEnv, static_cast<uint16_t>(k + 1), static_cast<int32_t>(mc.nextCacheSlot++), sp);
        }
      }
      emit(OP_MOV, ownEnvReg, newEnv, 0, 0, sp);
    }

    // Emit short-circuit check for logical assignments (`||=`, `&&=`, `??=`).
    // Returns jump patch indices that jump to `donePc` (skipping RHS evaluation and store).
    std::vector<size_t> emitLogicalAssignSkipCheck(const std::string &op, uint16_t curReg, const HirSpan &sp) {
      std::vector<size_t> skipJumps;
      if (op == "||=") {
        skipJumps.push_back(emit(OP_COND_BR, 0, curReg, 0, 0, sp));
      } else if (op == "&&=") {
        uint16_t notCur = allocReg();
        emit(OP_BOOL_NOT, notCur, curReg, 0, 0, sp);
        skipJumps.push_back(emit(OP_COND_BR, 0, notCur, 0, 0, sp));
      } else if (op == "??" "=") {
        uint16_t uReg = allocReg(), nReg = allocReg(), isU = allocReg(), isN = allocReg();
        emit(OP_CONST_UNDEF, uReg, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, isU, curReg, uReg, 0, sp);
        size_t brEval1 = emit(OP_COND_BR, 0, isU, 0, 0, sp);
        emit(OP_CONST_NULL, nReg, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, isN, curReg, nReg, 0, sp);
        size_t brEval2 = emit(OP_COND_BR, 0, isN, 0, 0, sp);
        skipJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
        uint32_t evalPc = curPc();
        patchJump(brEval1, evalPc);
        patchJump(brEval2, evalPc);
      }
      return skipJumps;
    }

    void emitValueCloneIfNeeded(uint16_t dst, uint16_t src, const std::string &type, const HirExpr *srcExpr, const HirSpan &sp) {
      if (isValueType(type, mc.prog) && (!srcExpr || srcExpr->kind != "new")) {
        emit(OP_CLONE_OBJ, dst, src, 0, 0, sp);
      } else if (dst != src) {
        emit(OP_MOV, dst, src, 0, 0, sp);
      }
    }

    void emitIntTagWrapIfNeeded(uint16_t reg, llvm::StringRef type, const HirSpan &sp) {
      int32_t w = intWrapImmForType(type);
      if (w != 0) emit(OP_INT_WRAP, reg, reg, 0, w, sp);
      else if (type == "u32") emit(OP_INT_WRAP, reg, reg, 0, -32, sp);
      else if (type == "u64" || type == "usize") emit(OP_INT_WRAP, reg, reg, 0, -64, sp);
    }

    void emitSubIntWrapIfNeeded(uint16_t reg, llvm::StringRef type, const HirSpan &sp) {
      int32_t w = intWrapImmForType(type);
      if (w != 0) emit(OP_INT_WRAP, reg, reg, 0, w, sp);
    }

    void emitReleaseSpansList(const std::vector<uint16_t> &regs, const HirSpan &sp) {
      for (auto it = regs.rbegin(); it != regs.rend(); ++it) {
        emit(OP_SPAN_RELEASE, 0, *it, 0, 0, sp);
      }
    }

    void emitReleaseSpansDownTo(size_t targetScopeDepth, const HirSpan &sp) {
      for (size_t d = spanScopes.size(); d-- > targetScopeDepth;) {
        emitReleaseSpansList(spanScopes[d], sp);
      }
    }

    void emitSpanReleases(const HirSpan &sp) {
      emitReleaseSpansDownTo(0, sp);
    }

    std::pair<size_t, size_t> emitOptNullCheck(uint16_t recvReg, const HirSpan &sp) {
      uint16_t uR = allocReg(), nR = allocReg(), eqU = allocReg(), eqN = allocReg();
      emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, eqU, recvReg, uR, 0, sp);
      size_t brNull1 = emit(OP_COND_BR, 0, eqU, 0, 0, sp);
      emit(OP_CONST_NULL, nR, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, eqN, recvReg, nR, 0, sp);
      size_t brNull2 = emit(OP_COND_BR, 0, eqN, 0, 0, sp);
      return {brNull1, brNull2};
    }

    void finishOptNullCheck(uint16_t dst, std::pair<size_t, size_t> brs, const HirSpan &sp) {
      size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
      uint32_t nullPc = curPc();
      patchJump(brs.first, nullPc);
      patchJump(brs.second, nullPc);
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      patchJump(brDone, curPc());
    }

    void emitStringIndexBoundsChecked(uint16_t dst, uint16_t strReg, uint16_t idxReg, const HirSpan &sp) {
      // OP_STR_CHAR_CODE_AT enforces exact `0 <= idx < str.length` -> `r01-t-bounds`.
      uint16_t chk = allocReg();
      emit(OP_STR_CHAR_CODE_AT, chk, strReg, idxReg, 0, sp);
      uint16_t one = allocReg(), endIdx = allocReg();
      emit(OP_CONST_I32, one, 0, 0, 1, sp);
      emit(OP_ADD_I32, endIdx, idxReg, one, 0, sp);
      emit(OP_STR_SLICE, dst, strReg, idxReg, static_cast<int32_t>(endIdx), sp);
    }

    void emitToF64Reg(uint16_t dst, uint16_t src, const HirSpan &sp) {
      if (mc.isV3) {
        emit(OP_CONV_SCALAR, dst, src, 0, 9, sp); // checked_to_f64
      } else {
        uint16_t mark = nextReg;
        uint16_t z = allocReg();
        emit(OP_CONST_F64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
        emit(OP_ADD_DYN, dst, src, z, 0, sp);
        nextReg = mark;
      }
    }

    void emitIsRuntimeNumber(uint16_t dstBool, uint16_t reg, const HirSpan &sp) {
      uint16_t mark = nextReg;
      if (mc.isV3) {
        uint16_t tyStr = allocReg(), numStr = allocReg();
        emit(OP_TYPEOF_OP, tyStr, reg, 0, 0, sp);
        emit(OP_CONST_STR, numStr, 0, 0, static_cast<int32_t>(mc.internStrUtf8("number")), sp);
        emit(OP_STRICT_EQ, dstBool, tyStr, numStr, 0, sp);
      } else {
        uint16_t z = allocReg(), probe = allocReg();
        emit(OP_CONST_I32, z, 0, 0, 0, sp);
        emit(OP_ADD_DYN, probe, reg, z, 0, sp);
        emit(OP_STRICT_EQ, dstBool, probe, reg, 0, sp);
      }
      nextReg = mark;
    }

    void emitStrictEqNumericSafe(uint16_t dst, uint16_t lReg, uint16_t rReg,
                                 llvm::StringRef lhsType, llvm::StringRef rhsType,
                                 bool isNeq, bool sameValueZero, const HirSpan &sp) {
      uint16_t mark = nextReg;
      if (!needsMixedNumericEq(lhsType, rhsType)) {
        if (!sameValueZero) {
          emit(OP_STRICT_EQ, dst, lReg, rReg, isNeq ? 1 : 0, sp);
          return;
        }
        emit(OP_STRICT_EQ, dst, lReg, rReg, 0, sp);
        size_t brDone1 = emit(OP_COND_BR, 0, dst, 0, 0, sp);
        uint16_t lNan = allocReg(), rNan = allocReg(), notLNan = allocReg();
        emit(OP_STRICT_EQ, lNan, lReg, lReg, 1, sp);
        emit(OP_BOOL_NOT, notLNan, lNan, 0, 0, sp);
        size_t brDone2 = emit(OP_COND_BR, 0, notLNan, 0, 0, sp);
        emit(OP_STRICT_EQ, rNan, rReg, rReg, 1, sp);
        emit(OP_MOV, dst, rNan, 0, 0, sp);
        uint32_t donePc = curPc();
        patchJump(brDone1, donePc);
        patchJump(brDone2, donePc);
        if (isNeq) emit(OP_BOOL_NOT, dst, dst, 0, 0, sp);
        nextReg = mark;
        return;
      }

      if (isAllSmallNumericType(lhsType) && isAllSmallNumericType(rhsType)) {
        uint16_t lf = lReg;
        if (lhsType != "f64" && lhsType != "number") {
          lf = allocReg();
          emitToF64Reg(lf, lReg, sp);
        }
        uint16_t rf = rReg;
        if (rhsType != "f64" && rhsType != "number") {
          rf = allocReg();
          emitToF64Reg(rf, rReg, sp);
        }
        if (!sameValueZero) {
          emit(OP_STRICT_EQ, dst, lf, rf, isNeq ? 1 : 0, sp);
          nextReg = mark;
          return;
        }
        emit(OP_STRICT_EQ, dst, lf, rf, 0, sp);
        size_t brDone1 = emit(OP_COND_BR, 0, dst, 0, 0, sp);
        uint16_t lNan = allocReg(), notLNan = allocReg();
        emit(OP_STRICT_EQ, lNan, lf, lf, 1, sp);
        emit(OP_BOOL_NOT, notLNan, lNan, 0, 0, sp);
        size_t brDone2 = emit(OP_COND_BR, 0, notLNan, 0, 0, sp);
        emit(OP_STRICT_EQ, dst, rf, rf, 1, sp);
        uint32_t donePc = curPc();
        patchJump(brDone1, donePc);
        patchJump(brDone2, donePc);
        if (isNeq) emit(OP_BOOL_NOT, dst, dst, 0, 0, sp);
        nextReg = mark;
        return;
      }

      // General union / nullable / dynamic numeric-safe equality:
      // 1. Same-tag fast check (handles null===null, undef===undef, string, ref, exact same numeric tag).
      emit(OP_STRICT_EQ, dst, lReg, rReg, 0, sp);
      std::vector<size_t> doneJumps;
      doneJumps.push_back(emit(OP_COND_BR, 0, dst, 0, 0, sp));
      // 2. SameValueZero NaN check (only when requested).
      if (sameValueZero) {
        uint16_t lNan = allocReg(), notLNan = allocReg(), rNan = allocReg();
        emit(OP_STRICT_EQ, lNan, lReg, lReg, 1, sp);
        emit(OP_BOOL_NOT, notLNan, lNan, 0, 0, sp);
        size_t brNotBothNan = emit(OP_COND_BR, 0, notLNan, 0, 0, sp);
        emit(OP_STRICT_EQ, rNan, rReg, rReg, 1, sp);
        emit(OP_MOV, dst, rNan, 0, 0, sp);
        doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
        patchJump(brNotBothNan, curPc());
      }
      // 3. Cross-tag numeric comparison ONLY when BOTH operands are runtime numbers!
      if (!isAllSmallNumericType(lhsType)) {
        uint16_t isNumL = allocReg(), notNumL = allocReg();
        emitIsRuntimeNumber(isNumL, lReg, sp);
        emit(OP_BOOL_NOT, notNumL, isNumL, 0, 0, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, notNumL, 0, 0, sp));
      }
      if (!isAllSmallNumericType(rhsType)) {
        uint16_t isNumR = allocReg(), notNumR = allocReg();
        emitIsRuntimeNumber(isNumR, rReg, sp);
        emit(OP_BOOL_NOT, notNumR, isNumR, 0, 0, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, notNumR, 0, 0, sp));
      }
      uint16_t lf = allocReg(), rf = allocReg();
      emitToF64Reg(lf, lReg, sp);
      emitToF64Reg(rf, rReg, sp);
      emit(OP_STRICT_EQ, dst, lf, rf, 0, sp);
      uint32_t donePc = curPc();
      for (size_t j : doneJumps) patchJump(j, donePc);
      if (isNeq) emit(OP_BOOL_NOT, dst, dst, 0, 0, sp);
      nextReg = mark;
    }

    void emitArrayPushVal(uint16_t outLenReg, uint16_t arrReg, uint16_t valReg, const HirSpan &sp) {
      uint16_t mark = nextReg;
      if (mc.isV3) {
        uint16_t dstLen = (outLenReg != 0xFFFF) ? outLenReg : allocReg();
        emit(OP_ARRAY_PUSH, dstLen, arrReg, valReg, 0, sp);
      } else {
        uint16_t oldLen = allocReg(), one = allocReg(), newLen = allocReg();
        emit(OP_ARRAY_LEN, oldLen, arrReg, 0, 0, sp);
        emit(OP_CONST_I32, one, 0, 0, 1, sp);
        emit(OP_ADD_I32, newLen, oldLen, one, 0, sp);
        emit(OP_ARRAY_RESIZE, valReg, arrReg, newLen, 0, sp);
        if (outLenReg != 0xFFFF) emit(OP_INT_WRAP, outLenReg, newLen, 0, -32, sp);
      }
      nextReg = mark;
    }

    void emitArrayCopyInto(uint16_t dstArr, uint16_t srcArr, const HirSpan &sp) {
      uint16_t mark = nextReg;
      uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
      uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg();
      emit(OP_ARRAY_LEN, len, srcArr, 0, 0, sp);
      emit(OP_CONST_I32, idx, 0, 0, 0, sp);
      emit(OP_CONST_I32, one, 0, 0, 1, sp);
      uint32_t hdrPc = curPc();
      emit(OP_FUEL, 0, 2, 0, 0, sp);
      emit(OP_LT_I32, cond, idx, len, 0, sp);
      emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
      size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
      emit(OP_ARRAY_GET, elem, srcArr, idx, 0, sp);
      emitArrayPushVal(0xFFFF, dstArr, elem, sp);
      emit(OP_ADD_I32, idx, idx, one, 0, sp);
      emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
      patchJump(brExit, curPc());
      nextReg = mark;
    }

    void emitIsRuntimeArray(uint16_t dstBool, uint16_t reg, const HirSpan &sp) {
      uint16_t mark = nextReg;
      emit(OP_CONST_BOOL, dstBool, 0, 0, 0, sp);
      std::vector<size_t> doneJumps;
      uint16_t tmp = allocReg(), cmp = allocReg();
      emit(OP_CONST_NULL, tmp, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, cmp, reg, tmp, 0, sp);
      doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
      if (mc.isV3) {
        uint16_t tyStr = allocReg(), objStr = allocReg(), notObj = allocReg();
        emit(OP_TYPEOF_OP, tyStr, reg, 0, 0, sp);
        emit(OP_CONST_STR, objStr, 0, 0, static_cast<int32_t>(mc.internStrUtf8("object")), sp);
        emit(OP_STRICT_EQ, cmp, tyStr, objStr, 0, sp);
        emit(OP_BOOL_NOT, notObj, cmp, 0, 0, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, notObj, 0, 0, sp));
      } else {
        uint16_t probe = allocReg();
        emit(OP_CONST_UNDEF, tmp, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, cmp, reg, tmp, 0, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
        emit(OP_CONST_BOOL, tmp, 0, 0, 1, sp);
        emit(OP_STRICT_EQ, cmp, reg, tmp, 0, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
        emit(OP_CONST_BOOL, tmp, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, cmp, reg, tmp, 0, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
        emit(OP_CONST_I32, tmp, 0, 0, 0, sp);
        emit(OP_ADD_DYN, probe, reg, tmp, 0, sp);
        emit(OP_STRICT_EQ, cmp, probe, reg, 0, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
        emit(OP_STRICT_EQ, cmp, reg, reg, 1, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
        emit(OP_CONST_STR, tmp, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
        emit(OP_ADD_DYN, probe, reg, tmp, 0, sp);
        emit(OP_STRICT_EQ, cmp, probe, reg, 0, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
      }
      uint16_t tid = allocReg(), zero = allocReg();
      emit(OP_GET_TYPE_ID, tid, reg, 0, 0, sp);
      emit(OP_CONST_I32, zero, 0, 0, 0, sp);
      emit(OP_STRICT_EQ, dstBool, tid, zero, 0, sp);
      uint32_t donePc = curPc();
      for (size_t j : doneJumps) patchJump(j, donePc);
      nextReg = mark;
    }

    void emitClampArrIndex(uint16_t outIdx, uint16_t rawVal, llvm::StringRef rawType,
                           uint16_t lenReg, uint16_t defaultReg, const HirSpan &sp) {
      uint16_t mark = nextReg;
      if (mayBeUndefinedType(rawType)) {
        uint16_t uR = allocReg(), isU = allocReg();
        emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, isU, rawVal, uR, 0, sp);
        size_t brUseDef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
        emit(OP_MOV, outIdx, rawVal, 0, 0, sp);
        size_t brHave = emit(OP_BR, 0, 0, 0, 0, sp);
        patchJump(brUseDef, curPc());
        emit(OP_MOV, outIdx, defaultReg, 0, 0, sp);
        patchJump(brHave, curPc());
      } else {
        emit(OP_MOV, outIdx, rawVal, 0, 0, sp);
      }
      uint16_t zero = allocReg(), cmp = allocReg(), notCmp = allocReg();
      emit(OP_CONST_I32, zero, 0, 0, 0, sp);
      // if (outIdx < 0) { outIdx = len + outIdx; if (outIdx < 0) outIdx = 0; }
      emit(OP_LT_I32, cmp, outIdx, zero, 0, sp);
      emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
      size_t brNonNeg = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
      emit(OP_ADD_I32, outIdx, lenReg, outIdx, 0, sp);
      emit(OP_LT_I32, cmp, outIdx, zero, 0, sp);
      emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
      size_t brClamped0 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
      emit(OP_MOV, outIdx, zero, 0, 0, sp);
      patchJump(brClamped0, curPc());
      patchJump(brNonNeg, curPc());
      // if (outIdx > len) outIdx = len;
      emit(OP_GT_I32, cmp, outIdx, lenReg, 0, sp);
      emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
      size_t brLeLen = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
      emit(OP_MOV, outIdx, lenReg, 0, 0, sp);
      patchJump(brLeLen, curPc());
      nextReg = mark;
    }

    void emitClampStrPos(uint16_t outIdx, uint16_t rawVal, llvm::StringRef rawType,
                         uint16_t lenReg, uint16_t defaultReg, const HirSpan &sp) {
      uint16_t mark = nextReg;
      if (mayBeUndefinedType(rawType)) {
        uint16_t uR = allocReg(), isU = allocReg();
        emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, isU, rawVal, uR, 0, sp);
        size_t brUseDef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
        emit(OP_MOV, outIdx, rawVal, 0, 0, sp);
        size_t brHave = emit(OP_BR, 0, 0, 0, 0, sp);
        patchJump(brUseDef, curPc());
        emit(OP_MOV, outIdx, defaultReg, 0, 0, sp);
        patchJump(brHave, curPc());
      } else {
        emit(OP_MOV, outIdx, rawVal, 0, 0, sp);
      }
      uint16_t zero = allocReg(), cmp = allocReg(), notCmp = allocReg();
      emit(OP_CONST_I32, zero, 0, 0, 0, sp);
      emit(OP_LT_I32, cmp, outIdx, zero, 0, sp);
      emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
      size_t brGe0 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
      emit(OP_MOV, outIdx, zero, 0, 0, sp);
      patchJump(brGe0, curPc());
      emit(OP_GT_I32, cmp, outIdx, lenReg, 0, sp);
      emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
      size_t brLeLen = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
      emit(OP_MOV, outIdx, lenReg, 0, 0, sp);
      patchJump(brLeLen, curPc());
      nextReg = mark;
    }

    void emitInvokeCallbackReg(uint16_t outReg, uint16_t cbReg, uint16_t cbArity,
                               const std::vector<uint16_t> &availArgs, const HirSpan &sp) {
      uint16_t mark = nextReg;
      uint16_t argc = std::min<uint16_t>(cbArity, static_cast<uint16_t>(availArgs.size()));
      uint16_t base = allocContig(static_cast<uint16_t>(1 + argc));
      emit(OP_MOV, base, cbReg, 0, 0, sp);
      for (uint16_t k = 0; k < argc; ++k) {
        emit(OP_MOV, static_cast<uint16_t>(base + 1 + k), availArgs[k], 0, 0, sp);
      }
      emit(OP_CALL_INDIRECT, outReg, base, argc, 0, sp);
      nextReg = mark;
    }

    void emitStrIndexOfImpl(uint16_t dst, uint16_t sReg, uint16_t qReg, uint16_t startReg,
                            bool isIncludes, bool isLast, const HirSpan &sp) {
      uint16_t mark = nextReg;
      uint16_t sLen = allocReg(), qLen = allocReg(), zero = allocReg(), one = allocReg();
      uint16_t maxStart = allocReg(), iReg = allocReg(), kReg = allocReg();
      uint16_t cmp = allocReg(), notCmp = allocReg(), pos = allocReg(), c1 = allocReg(), c2 = allocReg();
      emit(OP_STR_LEN, sLen, sReg, 0, 0, sp);
      emit(OP_STR_LEN, qLen, qReg, 0, 0, sp);
      emit(OP_CONST_I32, zero, 0, 0, 0, sp);
      emit(OP_CONST_I32, one, 0, 0, 1, sp);
      if (isIncludes) emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
      else emit(OP_CONST_I32, dst, 0, 0, -1, sp);

      std::vector<size_t> doneJumps;
      emit(OP_SUB_I32, maxStart, sLen, qLen, 0, sp);

      if (isLast) {
        // if (maxStart < 0) return -1;
        emit(OP_LT_I32, cmp, maxStart, zero, 0, sp);
        doneJumps.push_back(emit(OP_COND_BR, 0, cmp, 0, 0, sp));
        // iReg = clamp(startReg, 0, maxStart)
        emit(OP_MOV, iReg, startReg, 0, 0, sp);
        emit(OP_LT_I32, cmp, iReg, zero, 0, sp);
        emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
        size_t brGe0 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
        emit(OP_MOV, iReg, zero, 0, 0, sp);
        patchJump(brGe0, curPc());
        emit(OP_GT_I32, cmp, iReg, maxStart, 0, sp);
        emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
        size_t brLeMax = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
        emit(OP_MOV, iReg, maxStart, 0, 0, sp);
        patchJump(brLeMax, curPc());
        // if (qLen == 0) return iReg;
        emit(OP_STRICT_EQ, cmp, qLen, zero, 0, sp);
        emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
        size_t brNonEmpty = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
        emit(OP_MOV, dst, iReg, 0, 0, sp);
        doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
        patchJump(brNonEmpty, curPc());
      } else {
        // if (qLen == 0) return isIncludes ? true : startReg;
        emit(OP_STRICT_EQ, cmp, qLen, zero, 0, sp);
        emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
        size_t brNonEmpty = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
        if (isIncludes) emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
        else emit(OP_MOV, dst, startReg, 0, 0, sp);
        doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
        patchJump(brNonEmpty, curPc());
        emit(OP_MOV, iReg, startReg, 0, 0, sp);
      }

      uint32_t outerHdr = curPc();
      emit(OP_FUEL, 0, 2, 0, 0, sp);
      if (isLast) emit(OP_GE_I32, cmp, iReg, zero, 0, sp);
      else emit(OP_LE_I32, cmp, iReg, maxStart, 0, sp);
      emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
      doneJumps.push_back(emit(OP_COND_BR, 0, notCmp, 0, 0, sp));

      emit(OP_CONST_I32, kReg, 0, 0, 0, sp);
      uint32_t innerHdr = curPc();
      emit(OP_FUEL, 0, 2, 0, 0, sp);
      emit(OP_LT_I32, cmp, kReg, qLen, 0, sp);
      emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
      size_t brMatched = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
      emit(OP_ADD_I32, pos, iReg, kReg, 0, sp);
      emit(OP_STR_CHAR_CODE_AT, c1, sReg, pos, 0, sp);
      emit(OP_STR_CHAR_CODE_AT, c2, qReg, kReg, 0, sp);
      emit(OP_STRICT_EQ, cmp, c1, c2, 1, sp); // c1 != c2
      size_t brMismatch = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
      emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
      emit(OP_BR, 0, 0, 0, static_cast<int32_t>(innerHdr), sp);

      patchJump(brMatched, curPc());
      if (isIncludes) emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
      else emit(OP_MOV, dst, iReg, 0, 0, sp);
      doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));

      patchJump(brMismatch, curPc());
      if (isLast) emit(OP_SUB_I32, iReg, iReg, one, 0, sp);
      else emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
      emit(OP_BR, 0, 0, 0, static_cast<int32_t>(outerHdr), sp);

      uint32_t donePc = curPc();
      for (size_t j : doneJumps) patchJump(j, donePc);
      nextReg = mark;
    }

    void emitBinaryOp(uint16_t dst, llvm::StringRef op, llvm::StringRef resType,
                      llvm::StringRef lhsType, llvm::StringRef rhsType,
                      uint16_t lReg, uint16_t rReg, const HirSpan &sp) {
      // Equality
      if (op == "===" || op == "==" || op == "!==" || op == "!=") {
        bool isNeq = (op == "!==" || op == "!=");
        emitStrictEqNumericSafe(dst, lReg, rReg, lhsType, rhsType, isNeq, false, sp);
        return;
      }

      // String concatenation
      if (op == "+" && (resType == "string" || lhsType == "string" || rhsType == "string")) {
        emit(OP_STR_CONCAT, dst, lReg, rReg, 0, sp);
        return;
      }

      llvm::StringRef opType = (op == "<" || op == "<=" || op == ">" || op == ">=") ? lhsType : resType;
      if (opType.empty() || isUnionType(opType)) opType = lhsType;

      // f16 (IEEE-754 binary16: compute in f32 then round to binary16; exact with zero double-rounding for p=11 in p=24)
      if (opType == "f16") {
        if (mc.isV3) {
          if (op == "+") { emit(OP_ADD_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "-") { emit(OP_SUB_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "*") { emit(OP_MUL_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "/") { emit(OP_DIV_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "%") { emit(OP_REM_F32, dst, lReg, rReg, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "<") { emit(OP_LT_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == "<=") { emit(OP_LE_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == ">") { emit(OP_GT_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == ">=") { emit(OP_GE_F32, dst, lReg, rReg, 0, sp); return; }
        }
      }

      // f32
      if (opType == "f32") {
        if (mc.isV3) {
          if (op == "+") { emit(OP_ADD_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == "-") { emit(OP_SUB_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == "*") { emit(OP_MUL_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == "/") { emit(OP_DIV_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == "%") { emit(OP_REM_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == "<") { emit(OP_LT_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == "<=") { emit(OP_LE_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == ">") { emit(OP_GT_F32, dst, lReg, rReg, 0, sp); return; }
          if (op == ">=") { emit(OP_GE_F32, dst, lReg, rReg, 0, sp); return; }
        } else {
          // v2 compat: compute with strict f64 ops + f32_round!
          if (op == "+") { emit(OP_ADD_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "-") { emit(OP_SUB_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "*") { emit(OP_MUL_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "/") { emit(OP_DIV_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "%") { emit(OP_REM_DYN, dst, lReg, rReg, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); return; }
          if (op == "<") { emit(OP_LT_DYN, dst, lReg, rReg, 0, sp); return; }
          if (op == "<=") { emit(OP_LE_DYN, dst, lReg, rReg, 0, sp); return; }
          if (op == ">") { emit(OP_GT_DYN, dst, lReg, rReg, 0, sp); return; }
          if (op == ">=") { emit(OP_GE_DYN, dst, lReg, rReg, 0, sp); return; }
        }
      }

      // f64 / number
      if (opType == "f64" || opType == "number") {
        if (op == "+") { emit(OP_ADD_F64, dst, lReg, rReg, 0, sp); return; }
        if (op == "-") { emit(OP_SUB_F64, dst, lReg, rReg, 0, sp); return; }
        if (op == "*") { emit(OP_MUL_F64, dst, lReg, rReg, 0, sp); return; }
        if (op == "/") { emit(OP_DIV_F64, dst, lReg, rReg, 0, sp); return; }
        if (op == "%") { emit(OP_REM_DYN, dst, lReg, rReg, 0, sp); return; }
        if (op == "<") { emit(OP_LT_F64, dst, lReg, rReg, 0, sp); return; }
        if (op == "<=") { emit(OP_LE_F64, dst, lReg, rReg, 0, sp); return; }
        if (op == ">") { emit(OP_GT_F64, dst, lReg, rReg, 0, sp); return; }
        if (op == ">=") { emit(OP_GE_F64, dst, lReg, rReg, 0, sp); return; }
      }

      // u64 / usize
      if (opType == "u64" || opType == "usize") {
        if (op == "+") { emit(OP_ADD_I64, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
        if (op == "-") { emit(OP_SUB_I64, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
        if (op == "*") { emit(OP_MUL_I64, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
        if (op == "/") { emit(mc.isV3 ? OP_DIV_U64 : OP_DIV_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "%") { emit(mc.isV3 ? OP_REM_U64 : OP_REM_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "<") { emit(mc.isV3 ? OP_LT_U64 : OP_LT_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "<=") { emit(mc.isV3 ? OP_LE_U64 : OP_LE_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == ">") { emit(mc.isV3 ? OP_GT_U64 : OP_GT_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == ">=") { emit(mc.isV3 ? OP_GE_U64 : OP_GE_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "<<") { emit(mc.isV3 ? OP_SHL_I64 : OP_SHL_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
        if (op == ">>") { emit(mc.isV3 ? OP_USHR_I64 : OP_USHR_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
        if (op == ">>>") { emit(mc.isV3 ? OP_USHR_I64 : OP_USHR_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, -64, sp); return; }
      }

      // i64 / isize
      if (opType == "i64" || opType == "isize") {
        if (op == "+") { emit(OP_ADD_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "-") { emit(OP_SUB_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "*") { emit(OP_MUL_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "/") { emit(OP_DIV_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "%") { emit(OP_REM_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "<") { emit(OP_LT_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "<=") { emit(OP_LE_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == ">") { emit(OP_GT_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == ">=") { emit(OP_GE_I64, dst, lReg, rReg, 0, sp); return; }
        if (op == "<<") { emit(mc.isV3 ? OP_SHL_I64 : OP_SHL_I32, dst, lReg, rReg, 0, sp); return; }
        if (op == ">>") { emit(mc.isV3 ? OP_SHR_I64 : OP_SHR_I32, dst, lReg, rReg, 0, sp); return; }
        if (op == ">>>") { emit(mc.isV3 ? OP_USHR_I64 : OP_USHR_I32, dst, lReg, rReg, 0, sp); return; }
      }

      // u32 / u8 / u16
      if (opType == "u32" || opType == "u8" || opType == "u16") {
        if (op == "+") { emit(OP_ADD_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, opType == "u32" ? -32 : intWrapImmForType(opType), sp); return; }
        if (op == "-") { emit(OP_SUB_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, opType == "u32" ? -32 : intWrapImmForType(opType), sp); return; }
        if (op == "*") { emit(OP_MUL_I32, dst, lReg, rReg, 0, sp); emit(OP_INT_WRAP, dst, dst, 0, opType == "u32" ? -32 : intWrapImmForType(opType), sp); return; }
        if (op == "/") { emit(OP_DIV_U32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
        if (op == "%") { emit(OP_REM_U32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
        if (op == "<") { emit(OP_LT_U32, dst, lReg, rReg, 0, sp); return; }
        if (op == "<=") { emit(OP_LE_U32, dst, lReg, rReg, 0, sp); return; }
        if (op == ">") { emit(OP_GT_U32, dst, lReg, rReg, 0, sp); return; }
        if (op == ">=") { emit(OP_GE_U32, dst, lReg, rReg, 0, sp); return; }
      }

      // i32 / i8 / i16 / bitwise
      if (op == "&") { emit(OP_BIT_AND, dst, lReg, rReg, 0, sp); emitIntTagWrapIfNeeded(dst, opType, sp); return; }
      if (op == "|") { emit(OP_BIT_OR, dst, lReg, rReg, 0, sp); emitIntTagWrapIfNeeded(dst, opType, sp); return; }
      if (op == "^") { emit(OP_BIT_XOR, dst, lReg, rReg, 0, sp); emitIntTagWrapIfNeeded(dst, opType, sp); return; }
      if (op == "<<" || op == ">>" || op == ">>>") {
        int32_t shiftWidth = (opType == "i8" || opType == "u8") ? 8
                           : (opType == "i16" || opType == "u16") ? 16 : 32;
        if (!mc.isV3) {
          uint16_t lim = allocReg(), inRange = allocReg();
          emit(OP_CONST_U32, lim, 0, 0, shiftWidth, sp);
          emit(OP_LT_U32, inRange, rReg, lim, 0, sp);
          size_t brOk = emit(OP_COND_BR, 0, inRange, 0, 0, sp);
          emit(OP_UNREACHABLE_TRAP, 0, 0, 0, 0, sp);
          patchJump(brOk, curPc());
        }
        if (op == "<<") emit(OP_SHL_I32, dst, lReg, rReg, shiftWidth, sp);
        else if (op == ">>>" || opType == "u32" || opType == "u16" || opType == "u8") emit(OP_USHR_I32, dst, lReg, rReg, shiftWidth, sp);
        else emit(OP_SHR_I32, dst, lReg, rReg, shiftWidth, sp);
        emitIntTagWrapIfNeeded(dst, opType, sp);
        return;
      }

      if (opType == "i32" || opType == "i8" || opType == "i16") {
        if (op == "+") { emit(OP_ADD_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
        if (op == "-") { emit(OP_SUB_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
        if (op == "*") { emit(OP_MUL_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
        if (op == "/") { emit(OP_DIV_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
        if (op == "%") { emit(OP_REM_I32, dst, lReg, rReg, 0, sp); emitSubIntWrapIfNeeded(dst, opType, sp); return; }
        if (op == "<") { emit(OP_LT_I32, dst, lReg, rReg, 0, sp); return; }
        if (op == "<=") { emit(OP_LE_I32, dst, lReg, rReg, 0, sp); return; }
        if (op == ">") { emit(OP_GT_I32, dst, lReg, rReg, 0, sp); return; }
        if (op == ">=") { emit(OP_GE_I32, dst, lReg, rReg, 0, sp); return; }
      }

      // Dynamic / union numeric fallback
      if (op == "+") { emit(OP_ADD_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == "-") { emit(OP_SUB_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == "*") { emit(OP_MUL_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == "/") { emit(OP_DIV_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == "%") { emit(OP_REM_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == "<") { emit(OP_LT_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == "<=") { emit(OP_LE_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == ">") { emit(OP_GT_DYN, dst, lReg, rReg, 0, sp); return; }
      if (op == ">=") { emit(OP_GE_DYN, dst, lReg, rReg, 0, sp); return; }
      emit(OP_ADD_DYN, dst, lReg, rReg, 0, sp);
    }

    uint16_t compileExpr(const HirExpr *e, uint16_t preferredDst = 0xFFFF) {
      if (e && preferredDst == 0xFFFF) {
        if (e->kind == "this") {
          uint16_t r = (thisReg != 0xFFFF) ? thisReg : lookupLocal("this");
          if (r != 0xFFFF) return r;
        } else if (e->kind == "local") {
          uint16_t r = lookupLocal(e->name);
          if (r != 0xFFFF) return r;
        }
      }
      uint16_t dst = (preferredDst != 0xFFFF) ? preferredDst : allocReg();
      if (!e) {
        emit(OP_CONST_UNDEF, dst, 0, 0, 0, fn.span);
        return dst;
      }
      const auto &sp = e->span;

      if (e->kind == "undef") {
        emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        return dst;
      }
      if (e->kind == "null") {
        emit(OP_CONST_NULL, dst, 0, 0, 0, sp);
        return dst;
      }
      if (e->kind == "bool_lit") {
        emit(OP_CONST_BOOL, dst, 0, 0, e->boolVal ? 1 : 0, sp);
        return dst;
      }
      if (e->kind == "int_lit") {
        if (e->type == "i64" || e->type == "isize") {
          uint64_t bits = static_cast<uint64_t>(parseInt64Val(e->intVal));
          uint32_t idx = mc.internF64(bits);
          emit(OP_CONST_I64, dst, 0, 0, static_cast<int32_t>(idx), sp);
        } else if (e->type == "u64" || e->type == "usize") {
          uint64_t bits = parseUint64Val(e->intVal);
          uint32_t idx = mc.internF64(bits);
          emit(OP_CONST_U64, dst, 0, 0, static_cast<int32_t>(idx), sp);
        } else if (e->type == "u32") {
          uint32_t u = static_cast<uint32_t>(parseUint64Val(e->intVal));
          emit(OP_CONST_U32, dst, 0, 0, static_cast<int32_t>(u), sp);
        } else if (e->type == "u8" || e->type == "u16") {
          uint32_t u = static_cast<uint32_t>(parseUint64Val(e->intVal));
          emit(OP_CONST_U32, dst, 0, 0, static_cast<int32_t>(u), sp);
          emitSubIntWrapIfNeeded(dst, e->type, sp);
        } else if (e->type == "f16") {
          uint32_t bits = parseFloat16AsF32Bits(*e);
          emit(OP_CONST_F32, dst, 0, 0, static_cast<int32_t>(bits), sp);
        } else if (e->type == "f32") {
          uint32_t bits = parseFloat32Bits(*e);
          emit(OP_CONST_F32, dst, 0, 0, static_cast<int32_t>(bits), sp);
        } else if (e->type == "f64" || e->type == "number") {
          uint64_t bits = parseFloat64Bits(*e);
          uint32_t idx = mc.internF64(bits);
          emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(idx), sp);
        } else {
          int32_t v = static_cast<int32_t>(parseInt64Val(e->intVal));
          emit(OP_CONST_I32, dst, 0, 0, v, sp);
          emitSubIntWrapIfNeeded(dst, e->type, sp);
        }
        return dst;
      }
      if (e->kind == "float_lit") {
        if (e->type == "f16") {
          uint32_t bits = parseFloat16AsF32Bits(*e);
          emit(OP_CONST_F32, dst, 0, 0, static_cast<int32_t>(bits), sp);
        } else if (e->type == "f32") {
          uint32_t bits = parseFloat32Bits(*e);
          emit(OP_CONST_F32, dst, 0, 0, static_cast<int32_t>(bits), sp);
        } else {
          uint64_t bits = parseFloat64Bits(*e);
          uint32_t idx = mc.internF64(bits);
          emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(idx), sp);
        }
        return dst;
      }
      if (e->kind == "str_lit") {
        std::vector<uint16_t> units = e->codeUnits.empty() && !e->strVal.empty()
                                          ? utf8ToUtf16(e->strVal)
                                          : e->codeUnits;
        uint32_t idx = mc.internStr(units);
        emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(idx), sp);
        return dst;
      }
      if (e->kind == "this") {
        uint16_t r = (thisReg != 0xFFFF) ? thisReg : lookupLocal("this");
        if (r != 0xFFFF) {
          if (preferredDst == 0xFFFF) return r;
          emit(OP_MOV, dst, r, 0, 0, sp);
        } else {
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        }
        return dst;
      }
      if (e->kind == "local") {
        uint16_t r = lookupLocal(e->name);
        if (r != 0xFFFF) {
          if (preferredDst == 0xFFFF) return r;
          emit(OP_MOV, dst, r, 0, 0, sp);
        } else {
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        }
        return dst;
      }
      if (e->kind == "env_var") {
        emitEnvRead(dst, e->envDepth, e->envSlot, sp);
        return dst;
      }
      if (e->kind == "global") {
        uint32_t slot = 0;
        if (const auto *g = mc.prog.findGlobal(e->target)) slot = static_cast<uint32_t>(g->slotIndex);
        else {
          auto it = mc.staticFieldGlobalSlot.find(e->target);
          if (it != mc.staticFieldGlobalSlot.end()) slot = it->second;
        }
        emit(OP_GLOBAL_GET, dst, 0, 0, static_cast<int32_t>(slot), sp);
        return dst;
      }
      if (e->kind == "fn_ref" || e->kind == "closure") {
        auto fit = mc.prog.fnIndexById.find(e->target);
        if (fit == mc.prog.fnIndexById.end()) {
          error = "[unified-bc-fn] unknown closure/fn_ref target: " + e->target;
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        const auto &targetFn = mc.prog.functions[fit->second];
        uint16_t envR = resolveEnvRegForCallee(targetFn, sp);
        emit(OP_MAKE_CLOSURE, dst, envR, 0, static_cast<int32_t>(fit->second), sp);
        return dst;
      }
      if (e->kind == "unary") {
        if (e->op == "++" || e->op == "--") {
          // Prefix/postfix increment or decrement
          uint16_t oldVal = compileExpr(e->left.get());
          uint16_t one = allocReg();
          if (e->type == "f64" || e->type == "number") {
            uint64_t bits = 0x3ff0000000000000ULL;
            emit(OP_CONST_F64, one, 0, 0, static_cast<int32_t>(mc.internF64(bits)), sp);
          } else if (e->type == "f32" || e->type == "f16") {
            emit(OP_CONST_F32, one, 0, 0, 0x3f800000, sp);
          } else if (e->type == "i64" || e->type == "isize") {
            emit(OP_CONST_I64, one, 0, 0, static_cast<int32_t>(mc.internF64(1ULL)), sp);
          } else if (e->type == "u64" || e->type == "usize") {
            emit(OP_CONST_U64, one, 0, 0, static_cast<int32_t>(mc.internF64(1ULL)), sp);
          } else if (e->type == "u32") {
            emit(OP_CONST_U32, one, 0, 0, 1, sp);
          } else {
            emit(OP_CONST_I32, one, 0, 0, 1, sp);
          }
          uint16_t newVal = allocReg();
          emitBinaryOp(newVal, e->op == "++" ? "+" : "-", e->type, e->type, e->type, oldVal, one, sp);
          emitStoreToLValue(e->left.get(), newVal, sp);
          emit(OP_MOV, dst, e->prefix ? newVal : oldVal, 0, 0, sp);
          return dst;
        }
        uint16_t src = compileExpr(e->left.get());
        if (e->op == "!") {
          emit(OP_BOOL_NOT, dst, src, 0, 0, sp);
        } else if (e->op == "~") {
          emit(OP_BIT_NOT, dst, src, 0, 0, sp);
          emitIntTagWrapIfNeeded(dst, e->type, sp);
        } else if (e->op == "-") {
          if (e->type == "f16") {
            if (mc.isV3) { emit(OP_NEG_F32, dst, src, 0, 0, sp); emit(OP_F16_ROUND, dst, dst, 0, 0, sp); }
            else { emit(OP_NEG_DYN, dst, src, 0, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); }
          } else if (e->type == "f32") {
            if (mc.isV3) emit(OP_NEG_F32, dst, src, 0, 0, sp);
            else { emit(OP_NEG_DYN, dst, src, 0, 0, sp); emit(OP_F32_ROUND, dst, dst, 0, 0, sp); }
          } else if (e->type == "f64" || e->type == "number") {
            emit(OP_NEG_F64, dst, src, 0, 0, sp);
          } else if (e->type == "i32" || e->type == "i8" || e->type == "i16") {
            emit(OP_NEG_I32, dst, src, 0, 0, sp);
            emitSubIntWrapIfNeeded(dst, e->type, sp);
          } else {
            emit(OP_NEG_DYN, dst, src, 0, 0, sp);
          }
        } else {
          emit(OP_MOV, dst, src, 0, 0, sp);
        }
        return dst;
      }
      if (e->kind == "binary") {
        uint16_t exprMark = nextReg;
        size_t spanCnt = spanScopes.back().size();
        if (e->op == "&&" || e->op == "||") {
          uint16_t l = compileExpr(e->left.get(), dst);
          if (l != dst) emit(OP_MOV, dst, l, 0, 0, sp);
          uint16_t condR = dst;
          if (e->op == "&&") {
            condR = allocReg();
            emit(OP_BOOL_NOT, condR, dst, 0, 0, sp);
          }
          size_t brDone = emit(OP_COND_BR, 0, condR, 0, 0, sp);
          uint16_t r = compileExpr(e->right.get(), dst);
          if (r != dst) emit(OP_MOV, dst, r, 0, 0, sp);
          patchJump(brDone, curPc());
          if (spanScopes.back().size() == spanCnt) nextReg = exprMark;
          return dst;
        }
        uint16_t l = compileExpr(e->left.get());
        uint16_t r = compileExpr(e->right.get());
        emitBinaryOp(dst, e->op, e->type, e->left ? e->left->type : "", e->right ? e->right->type : "", l, r, sp);
        if (spanScopes.back().size() == spanCnt) nextReg = exprMark;
        return dst;
      }
      if (e->kind == "nullish") {
        uint16_t l = compileExpr(e->left.get(), dst);
        if (l != dst) emit(OP_MOV, dst, l, 0, 0, sp);
        uint16_t uReg = allocReg();
        uint16_t nReg = allocReg();
        uint16_t isU = allocReg();
        uint16_t isN = allocReg();
        emit(OP_CONST_UNDEF, uReg, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, isU, dst, uReg, 0, sp);
        size_t brEvalRhs1 = emit(OP_COND_BR, 0, isU, 0, 0, sp);
        emit(OP_CONST_NULL, nReg, 0, 0, 0, sp);
        emit(OP_STRICT_EQ, isN, dst, nReg, 0, sp);
        size_t brEvalRhs2 = emit(OP_COND_BR, 0, isN, 0, 0, sp);
        size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
        uint32_t rhsPc = curPc();
        patchJump(brEvalRhs1, rhsPc);
        patchJump(brEvalRhs2, rhsPc);
        uint16_t r = compileExpr(e->right.get(), dst);
        if (r != dst) emit(OP_MOV, dst, r, 0, 0, sp);
        patchJump(brDone, curPc());
        return dst;
      }
      if (e->kind == "ternary") {
        uint16_t c = compileExpr(e->cond.get());
        uint16_t notC = allocReg();
        emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
        size_t brElse = emit(OP_COND_BR, 0, notC, 0, 0, sp);
        uint16_t tv = compileExpr(e->thenExpr.get(), dst);
        if (tv != dst) emit(OP_MOV, dst, tv, 0, 0, sp);
        size_t brEnd = emit(OP_BR, 0, 0, 0, 0, sp);
        patchJump(brElse, curPc());
        uint16_t ev = compileExpr(e->elseExpr.get(), dst);
        if (ev != dst) emit(OP_MOV, dst, ev, 0, 0, sp);
        patchJump(brEnd, curPc());
        return dst;
      }
      if (e->kind == "assign") {
        if (e->op.empty() || e->op == "=") {
          uint16_t r = compileExpr(e->right.get());
          emitValueCloneIfNeeded(dst, r, e->type, e->right.get(), sp);
          emitStoreToLValue(e->left.get(), dst, sp);
          return dst;
        }
        if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
          uint16_t cur = compileExpr(e->left.get());
          if (cur != dst) emit(OP_MOV, dst, cur, 0, 0, sp);
          auto skips = emitLogicalAssignSkipCheck(e->op, dst, sp);
          uint16_t r = compileExpr(e->right.get());
          emitValueCloneIfNeeded(dst, r, e->type, e->right.get(), sp);
          emitStoreToLValue(e->left.get(), dst, sp);
          uint32_t donePc = curPc();
          for (size_t j : skips) patchJump(j, donePc);
          return dst;
        }
        // Compound assignment: `+=`, `-=`, etc.
        std::string binOp = e->op.substr(0, e->op.size() - 1);
        uint16_t cur = compileExpr(e->left.get());
        uint16_t rhs = compileExpr(e->right.get());
        emitBinaryOp(dst, binOp, e->type, e->left ? e->left->type : e->type, e->right ? e->right->type : e->type, cur, rhs, sp);
        emitStoreToLValue(e->left.get(), dst, sp);
        return dst;
      }
      if (e->kind == "prop_get" || e->kind == "opt_prop") {
        // Check ECS component column binding!
        if (e->receiver && e->receiver->kind == "local") {
          auto eit = ecsBindings.find(e->receiver->name);
          if (eit != ecsBindings.end() && mc.isV3) {
            int32_t colAndField = (static_cast<int32_t>(eit->second.colIdx) << 16) | (e->fieldIndex & 0xFFFF);
            emit(OP_ECS_COL_GET, dst, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
            return dst;
          }
        }
        uint16_t recv = compileExpr(e->receiver.get());
        std::pair<size_t, size_t> optBrs{0, 0};
        bool isOpt = (e->kind == "opt_prop" || e->optional);
        if (isOpt) optBrs = emitOptNullCheck(recv, sp);
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        if (e->name == "length" && recvBaseTy == "string") {
          emit(OP_STR_LEN, dst, recv, 0, 0, sp);
        } else if (e->name == "length" && (isArrayType(recvBaseTy) || isSpanType(recvBaseTy))) {
          emit(OP_ARRAY_LEN, dst, recv, 0, 0, sp);
        } else if (!e->target.empty() && mc.prog.fnIndexById.count(e->target)) {
          // Getter call
          uint16_t argBase = allocContig(1);
          emit(OP_MOV, argBase, recv, 0, 0, sp);
          uint32_t fnIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(e->target));
          emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, dst, argBase, 1, static_cast<int32_t>(fnIdx), sp);
        } else {
          emit(OP_FIELD_GET, dst, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
        }
        if (isOpt) finishOptNullCheck(dst, optBrs, sp);
        return dst;
      }
      if (e->kind == "prop_set") {
        // Check ECS component column binding!
        if (e->receiver && e->receiver->kind == "local") {
          auto eit = ecsBindings.find(e->receiver->name);
          if (eit != ecsBindings.end() && mc.isV3) {
            int32_t colAndField = (static_cast<int32_t>(eit->second.colIdx) << 16) | (e->fieldIndex & 0xFFFF);
            uint16_t valReg = compileExpr(e->right.get());
            if (!e->op.empty() && e->op != "=") {
              std::string binOp = e->op.substr(0, e->op.size() - 1);
              uint16_t oldVal = allocReg();
              emit(OP_ECS_COL_GET, oldVal, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
              emitBinaryOp(dst, binOp, e->type, e->type, e->right ? e->right->type : e->type, oldVal, valReg, sp);
              valReg = dst;
            } else if (dst != valReg) {
              emit(OP_MOV, dst, valReg, 0, 0, sp);
            }
            emit(OP_ECS_COL_SET, valReg, eit->second.chunkCtxReg, eit->second.rowReg, colAndField, sp);
            return dst;
          }
        }
        uint16_t recv = compileExpr(e->receiver.get());
        bool isLogicalAssign = (e->op == "||=" || e->op == "&&=" || e->op == "??" "=");
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        if (e->name == "length" && isArrayType(recvBaseTy)) {
          uint16_t valReg = compileExpr(e->right.get());
          if (!e->op.empty() && e->op != "=") {
            std::string binOp = e->op.substr(0, e->op.size() - 1);
            uint16_t oldLen = allocReg();
            emit(OP_ARRAY_LEN, oldLen, recv, 0, 0, sp);
            emitBinaryOp(dst, binOp, e->type, "u32", e->right ? e->right->type : e->type, oldLen, valReg, sp);
          } else if (dst != valReg) {
            emit(OP_MOV, dst, valReg, 0, 0, sp);
          }
          emit(OP_ARRAY_RESIZE, 0xFFFF, recv, dst, 0, sp);
          return dst;
        }
        bool isSetterCall = !e->target.empty() && mc.prog.fnIndexById.count(e->target);
        if (isLogicalAssign) {
          uint16_t oldVal = allocReg();
          if (isSetterCall) {
            std::string getterId;
            std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
            for (const HirTypeDecl *td = mc.prog.findType(ownerTy); td != nullptr;
                 td = td->baseClass.empty() ? nullptr : mc.prog.findType(td->baseClass)) {
              for (const auto &m : td->methods) {
                if (m.kind == "getter" && m.name == e->name && mc.prog.fnIndexById.count(m.functionId)) {
                  getterId = m.functionId;
                  break;
                }
              }
              if (!getterId.empty()) break;
            }
            if (!getterId.empty()) {
              uint16_t gArg = allocContig(1);
              emit(OP_MOV, gArg, recv, 0, 0, sp);
              uint32_t gIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(getterId));
              emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, oldVal, gArg, 1, static_cast<int32_t>(gIdx), sp);
            } else if (e->fieldIndex >= 0) {
              emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
            } else {
              error = "[unified-bc-prop-set] logical assignment on write-only setter '" + e->name + "' without getter";
              emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
              return dst;
            }
          } else {
            emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
          }
          if (oldVal != dst) emit(OP_MOV, dst, oldVal, 0, 0, sp);
          auto skips = emitLogicalAssignSkipCheck(e->op, dst, sp);
          uint16_t rhs = compileExpr(e->right.get());
          emitValueCloneIfNeeded(dst, rhs, e->type, e->right.get(), sp);
          if (isSetterCall) {
            uint16_t argBase = allocContig(2);
            emit(OP_MOV, argBase, recv, 0, 0, sp);
            emit(OP_MOV, argBase + 1, dst, 0, 0, sp);
            uint32_t fnIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(e->target));
            emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, allocReg(), argBase, 2, static_cast<int32_t>(fnIdx), sp);
          } else {
            emit(OP_FIELD_SET, dst, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
          }
          uint32_t donePc = curPc();
          for (size_t j : skips) patchJump(j, donePc);
          return dst;
        }
        uint16_t valReg = compileExpr(e->right.get());
        if (!e->op.empty() && e->op != "=") {
          std::string binOp = e->op.substr(0, e->op.size() - 1);
          uint16_t oldVal = allocReg();
          if (isSetterCall) {
            std::string getterId;
            std::string ownerTy = !e->ownerType.empty() ? e->ownerType : recvBaseTy;
            for (const HirTypeDecl *td = mc.prog.findType(ownerTy); td != nullptr;
                 td = td->baseClass.empty() ? nullptr : mc.prog.findType(td->baseClass)) {
              for (const auto &m : td->methods) {
                if (m.kind == "getter" && m.name == e->name && mc.prog.fnIndexById.count(m.functionId)) {
                  getterId = m.functionId;
                  break;
                }
              }
              if (!getterId.empty()) break;
            }
            if (!getterId.empty()) {
              uint16_t gArg = allocContig(1);
              emit(OP_MOV, gArg, recv, 0, 0, sp);
              uint32_t gIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(getterId));
              emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, oldVal, gArg, 1, static_cast<int32_t>(gIdx), sp);
            } else if (e->fieldIndex >= 0) {
              emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
            } else {
              error = "[unified-bc-prop-set] compound assignment on write-only setter '" + e->name + "' without getter";
              emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
              return dst;
            }
          } else {
            emit(OP_FIELD_GET, oldVal, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
          }
          emitBinaryOp(dst, binOp, e->type, e->type, e->right ? e->right->type : e->type, oldVal, valReg, sp);
        } else {
          emitValueCloneIfNeeded(dst, valReg, e->type, e->right.get(), sp);
        }
        if (isSetterCall) {
          uint16_t argBase = allocContig(2);
          emit(OP_MOV, argBase, recv, 0, 0, sp);
          emit(OP_MOV, argBase + 1, dst, 0, 0, sp);
          uint32_t fnIdx = static_cast<uint32_t>(mc.prog.fnIndexById.at(e->target));
          emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT, allocReg(), argBase, 2, static_cast<int32_t>(fnIdx), sp);
        } else {
          emit(OP_FIELD_SET, dst, recv, static_cast<uint16_t>(e->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
        }
        return dst;
      }
      if (e->kind == "elem_get" || e->kind == "opt_elem") {
        uint16_t recv = compileExpr(e->receiver.get());
        bool isOpt = (e->kind == "opt_elem" || e->optional);
        std::pair<size_t, size_t> optBrs{0, 0};
        if (isOpt) optBrs = emitOptNullCheck(recv, sp);
        uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : e->right.get());
        std::string recvBaseTy = e->receiver ? stripNullish(e->receiver->type) : "";
        if (recvBaseTy == "string") {
          emitStringIndexBoundsChecked(dst, recv, idx, sp);
        } else {
          emit(OP_ARRAY_GET, dst, recv, idx, 0, sp);
        }
        if (isOpt) finishOptNullCheck(dst, optBrs, sp);
        return dst;
      }
      if (e->kind == "elem_set") {
        uint16_t recv = compileExpr(e->receiver.get());
        uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : e->left.get());
        const HirExpr *rhsNode = (e->args.size() >= 2) ? e->args[1].get() : e->right.get();
        if (e->op == "||=" || e->op == "&&=" || e->op == "??" "=") {
          uint16_t oldVal = allocReg();
          emit(OP_ARRAY_GET, oldVal, recv, idx, 0, sp);
          if (oldVal != dst) emit(OP_MOV, dst, oldVal, 0, 0, sp);
          auto skips = emitLogicalAssignSkipCheck(e->op, dst, sp);
          uint16_t rhs = compileExpr(rhsNode);
          emitValueCloneIfNeeded(dst, rhs, e->type, rhsNode, sp);
          if (mc.isV3 && e->receiver && isMutSpanType(e->receiver->type)) {
            emit(OP_SPAN_SET, dst, recv, idx, 0, sp);
          } else {
            emit(OP_ARRAY_SET, dst, recv, idx, 0, sp);
          }
          uint32_t donePc = curPc();
          for (size_t j : skips) patchJump(j, donePc);
          return dst;
        }
        uint16_t rhs = compileExpr(rhsNode);
        if (!e->op.empty() && e->op != "=") {
          std::string binOp = e->op.substr(0, e->op.size() - 1);
          uint16_t oldVal = allocReg();
          emit(OP_ARRAY_GET, oldVal, recv, idx, 0, sp);
          emitBinaryOp(dst, binOp, e->type, e->type, rhsNode ? rhsNode->type : e->type, oldVal, rhs, sp);
        } else {
          emitValueCloneIfNeeded(dst, rhs, e->type, rhsNode, sp);
        }
        if (mc.isV3 && e->receiver && isMutSpanType(e->receiver->type)) {
          emit(OP_SPAN_SET, dst, recv, idx, 0, sp);
        } else {
          emit(OP_ARRAY_SET, dst, recv, idx, 0, sp);
        }
        return dst;
      }
      if (e->kind == "array_lit" || e->kind == "tuple_lit") {
        bool hasSpread = false;
        for (const auto &a : e->args) {
          if (a && a->kind == "spread") { hasSpread = true; break; }
        }
        if (!hasSpread) {
          uint16_t cnt = static_cast<uint16_t>(e->args.size());
          uint16_t base = allocContig(cnt);
          for (uint16_t i = 0; i < cnt; ++i) {
            compileExpr(e->args[i].get(), base + i);
          }
          emit(OP_ARRAY_NEW, dst, base, cnt, 0, sp);
          return dst;
        }
        emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
        for (const auto &a : e->args) {
          if (a && a->kind == "spread") {
            uint16_t src = compileExpr(a->left.get());
            emitArrayCopyInto(dst, src, sp);
          } else {
            uint16_t val = compileExpr(a.get());
            emitArrayPushVal(0xFFFF, dst, val, sp);
          }
        }
        return dst;
      }
      if (e->kind == "object_lit") {
        const auto *td = mc.prog.findType(e->type);
        uint16_t scalarF = static_cast<uint16_t>(std::max<size_t>(e->props.size(), 1));
        uint16_t refF = 0;
        int32_t typeId = 1;
        if (td) {
          typeId = td->numericTypeId;
          auto tit = mc.typeTableIndexById.find(td->id);
          if (tit != mc.typeTableIndexById.end()) {
            scalarF = mc.typeTable[tit->second].scalarFields;
            refF = mc.typeTable[tit->second].refFields;
          }
        }
        emit(OP_NEW_OBJ, dst, scalarF, refF, typeId, sp);
        auto emitCopyFieldsFromDecl = [&](uint16_t srcReg, const HirTypeDecl *srcTd) {
          if (!srcTd || !td) return;
          uint16_t mark = nextReg;
          uint16_t tmp = allocReg();
          for (const auto &sf : srcTd->fields) {
            if (!sf.name.empty() && sf.name[0] == '#') continue;
            int32_t dstIdx = -1;
            for (const auto &df : td->fields) {
              if (df.name == sf.name) { dstIdx = df.index; break; }
            }
            if (dstIdx < 0) continue;
            emit(OP_FIELD_GET, tmp, srcReg, static_cast<uint16_t>(sf.index), static_cast<int32_t>(mc.nextCacheSlot++), sp);
            if (isValueType(sf.type, mc.prog)) emit(OP_CLONE_OBJ, tmp, tmp, 0, 0, sp);
            emit(OP_FIELD_SET, tmp, dst, static_cast<uint16_t>(dstIdx), static_cast<int32_t>(mc.nextCacheSlot++), sp);
          }
          nextReg = mark;
        };
        for (size_t i = 0; i < e->props.size(); ++i) {
          if (e->props[i].spread) {
            uint16_t srcReg = compileExpr(e->props[i].value.get());
            std::string rawSrcTy = e->props[i].value ? e->props[i].value->type : "";
            std::string nonNullSrcTy = stripNullish(rawSrcTy);
            std::pair<size_t, size_t> nullBrs{0, 0};
            bool checkNull = mayBeNullishType(rawSrcTy);
            if (checkNull) nullBrs = emitOptNullCheck(srcReg, sp);
            auto arms = splitUnionArms(nonNullSrcTy);
            std::vector<const HirTypeDecl *> srcDecls;
            for (auto arm : arms) {
              if (const auto *stdDecl = mc.prog.findType(arm)) srcDecls.push_back(stdDecl);
            }
            if (srcDecls.size() == 1) {
              emitCopyFieldsFromDecl(srcReg, srcDecls[0]);
            } else if (srcDecls.size() > 1) {
              uint16_t mark = nextReg;
              uint16_t tidReg = allocReg(), cReg = allocReg(), eqReg = allocReg(), notEq = allocReg();
              emit(OP_GET_TYPE_ID, tidReg, srcReg, 0, 0, sp);
              std::vector<size_t> doneJumps;
              for (size_t ai = 0; ai < srcDecls.size(); ++ai) {
                if (ai + 1 < srcDecls.size()) {
                  emit(OP_CONST_I32, cReg, 0, 0, srcDecls[ai]->numericTypeId, sp);
                  emit(OP_STRICT_EQ, eqReg, tidReg, cReg, 0, sp);
                  emit(OP_BOOL_NOT, notEq, eqReg, 0, 0, sp);
                  size_t brNext = emit(OP_COND_BR, 0, notEq, 0, 0, sp);
                  emitCopyFieldsFromDecl(srcReg, srcDecls[ai]);
                  doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
                  patchJump(brNext, curPc());
                } else {
                  emitCopyFieldsFromDecl(srcReg, srcDecls[ai]);
                }
              }
              uint32_t endPc = curPc();
              for (size_t j : doneJumps) patchJump(j, endPc);
              nextReg = mark;
            }
            if (checkNull) {
              uint32_t skipPc = curPc();
              patchJump(nullBrs.first, skipPc);
              patchJump(nullBrs.second, skipPc);
            }
            continue;
          }
          uint16_t fidx = static_cast<uint16_t>(i);
          std::string fieldTy;
          if (td) {
            for (const auto &f : td->fields) {
              if (f.name == e->props[i].key) { fidx = static_cast<uint16_t>(f.index); fieldTy = f.type; break; }
            }
          }
          uint16_t val = compileExpr(e->props[i].value.get());
          uint16_t storeVal = val;
          if (!fieldTy.empty() && isValueType(fieldTy, mc.prog) &&
              (!e->props[i].value || e->props[i].value->kind != "new")) {
            storeVal = allocReg();
            emit(OP_CLONE_OBJ, storeVal, val, 0, 0, sp);
          }
          emit(OP_FIELD_SET, storeVal, dst, fidx, static_cast<int32_t>(mc.nextCacheSlot++), sp);
        }
        return dst;
      }
      if (e->kind == "new") {
        const auto *td = mc.prog.findType(e->ownerType.empty() ? e->type : e->ownerType);
        uint16_t scalarF = 1, refF = 0;
        int32_t typeId = 1;
        std::string ctorId = e->target;
        if (td) {
          typeId = td->numericTypeId;
          if (ctorId.empty()) ctorId = td->constructorId;
          auto tit = mc.typeTableIndexById.find(td->id);
          if (tit != mc.typeTableIndexById.end()) {
            scalarF = mc.typeTable[tit->second].scalarFields;
            refF = mc.typeTable[tit->second].refFields;
          }
        }
        emit(OP_NEW_OBJ, dst, scalarF, refF, typeId, sp);
        auto fit = mc.prog.fnIndexById.find(ctorId);
        if (fit != mc.prog.fnIndexById.end()) {
          uint16_t argCount = static_cast<uint16_t>(1 + e->args.size());
          uint16_t argBase = allocContig(argCount);
          emit(OP_MOV, argBase, dst, 0, 0, sp);
          for (size_t i = 0; i < e->args.size(); ++i) {
            compileExpr(e->args[i].get(), argBase + 1 + static_cast<uint16_t>(i));
          }
          uint16_t tmpRet = allocReg();
          emit(mc.isV3 && mc.opts.useHotCalls ? OP_CALL_HOT : OP_CALL_DIRECT,
               tmpRet, argBase, argCount, static_cast<int32_t>(fit->second), sp);
        }
        emit(OP_MARK_INIT, 0, dst, 0, 0, sp);
        return dst;
      }
      if (e->kind == "call" || e->kind == "super_ctor" || e->kind == "super_method") {
        auto fit = mc.prog.fnIndexById.find(e->target);
        if (fit == mc.prog.fnIndexById.end()) {
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        const auto &calleeFn = mc.prog.functions[fit->second];
        if (e->kind == "call" && mc.fnExpectsEnvParam(calleeFn)) {
          uint16_t userArgc = static_cast<uint16_t>(e->args.size());
          uint16_t callUserArgc = std::max<uint16_t>(userArgc, static_cast<uint16_t>(calleeFn.params.size()));
          uint16_t argBase = allocContig(static_cast<uint16_t>(1 + callUserArgc));
          for (uint16_t i = 0; i < userArgc; ++i) {
            uint16_t v = compileExpr(e->args[i].get());
            emitValueCloneIfNeeded(static_cast<uint16_t>(argBase + 1 + i), v,
                                   e->args[i] ? e->args[i]->type : "", e->args[i].get(), sp);
          }
          for (uint16_t i = userArgc; i < callUserArgc; ++i) {
            emit(OP_CONST_UNDEF, static_cast<uint16_t>(argBase + 1 + i), 0, 0, 0, sp);
          }
          uint16_t envReg = resolveEnvRegForCallee(calleeFn, sp);
          emit(OP_MAKE_CLOSURE, argBase, envReg, 0, static_cast<int32_t>(fit->second), sp);
          emit(OP_CALL_INDIRECT, dst, argBase, callUserArgc, 0, sp);
          return dst;
        }
        bool hasRecv = (e->kind == "super_method" && e->receiver != nullptr);
        uint16_t argc = static_cast<uint16_t>(e->args.size() + (hasRecv ? 1 : 0));
        uint16_t argBase = allocContig(argc);
        uint16_t pos = 0;
        if (hasRecv) compileExpr(e->receiver.get(), argBase + pos++);
        for (const auto &a : e->args) {
          uint16_t v = compileExpr(a.get());
          emitValueCloneIfNeeded(argBase + pos++, v, a ? a->type : "", a.get(), sp);
        }
        uint8_t callOp = (mc.isV3 && mc.opts.useHotCalls && e->kind == "call") ? OP_CALL_HOT : OP_CALL_DIRECT;
        emit(callOp, dst, argBase, argc, static_cast<int32_t>(fit->second), sp);
        return dst;
      }
      if (e->kind == "method_call") {
        uint16_t argc = static_cast<uint16_t>(1 + e->args.size());
        uint16_t argBase = allocContig(argc);
        compileExpr(e->receiver.get(), argBase);
        std::pair<size_t, size_t> optBrs{0, 0};
        if (e->optional) optBrs = emitOptNullCheck(argBase, sp);
        for (size_t i = 0; i < e->args.size(); ++i) {
          uint16_t v = compileExpr(e->args[i].get());
          emitValueCloneIfNeeded(argBase + 1 + static_cast<uint16_t>(i), v, e->args[i] ? e->args[i]->type : "", e->args[i].get(), sp);
        }
        // Check if virtual dispatch is needed across subclasses!
        std::vector<std::pair<int32_t, uint32_t>> overrides;
        if (!e->ownerType.empty() && e->vtableSlot >= 0) {
          std::vector<const HirTypeDecl *> desc;
          mc.collectAllDescendants(e->ownerType, desc);
          for (const auto *d : desc) {
            for (const auto &m : d->methods) {
              if (m.vtableSlot == e->vtableSlot && m.kind == "method") {
                auto fit = mc.prog.fnIndexById.find(m.functionId);
                if (fit != mc.prog.fnIndexById.end()) {
                  overrides.push_back({d->numericTypeId, static_cast<uint32_t>(fit->second)});
                }
                break;
              }
            }
          }
        }
        if (mc.isV3 && overrides.size() > 1) {
          emit(OP_CALL_VTABLE, dst, argBase, argc, e->vtableSlot, sp);
        } else if (!mc.isV3 && overrides.size() > 1) {
          // v2 dynamic dispatch chain via `get_type_id`
          uint16_t tidReg = allocReg();
          emit(OP_GET_TYPE_ID, tidReg, argBase, 0, 0, sp);
          std::vector<size_t> doneJumps;
          for (size_t i = 0; i < overrides.size(); ++i) {
            if (i + 1 < overrides.size()) {
              uint16_t cReg = allocReg(), eqReg = allocReg(), neqReg = allocReg();
              emit(OP_CONST_I32, cReg, 0, 0, overrides[i].first, sp);
              emit(OP_STRICT_EQ, eqReg, tidReg, cReg, 0, sp);
              emit(OP_BOOL_NOT, neqReg, eqReg, 0, 0, sp);
              size_t brNext = emit(OP_COND_BR, 0, neqReg, 0, 0, sp);
              emit(OP_CALL_METHOD, dst, argBase, argc, static_cast<int32_t>(overrides[i].second), sp);
              doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
              patchJump(brNext, curPc());
            } else {
              emit(OP_CALL_METHOD, dst, argBase, argc, static_cast<int32_t>(overrides[i].second), sp);
            }
          }
          uint32_t endPc = curPc();
          for (size_t j : doneJumps) patchJump(j, endPc);
        } else {
          auto fit = mc.prog.fnIndexById.find(e->target);
          if (fit != mc.prog.fnIndexById.end()) {
            uint8_t op = (mc.isV3 && mc.opts.useHotCalls) ? OP_CALL_HOT : OP_CALL_METHOD;
            emit(op, dst, argBase, argc, static_cast<int32_t>(fit->second), sp);
          } else {
            emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          }
        }
        if (e->optional) finishOptNullCheck(dst, optBrs, sp);
        return dst;
      }
      if (e->kind == "call_indirect" || e->kind == "opt_call") {
        uint16_t argc = static_cast<uint16_t>(e->args.size());
        uint16_t base = allocContig(static_cast<uint16_t>(1 + argc));
        compileExpr(e->receiver ? e->receiver.get() : e->left.get(), base);
        bool isOpt = (e->kind == "opt_call" || e->optional);
        std::pair<size_t, size_t> optBrs{0, 0};
        if (isOpt) optBrs = emitOptNullCheck(base, sp);
        for (uint16_t i = 0; i < argc; ++i) {
          compileExpr(e->args[i].get(), base + 1 + i);
        }
        emit(OP_CALL_INDIRECT, dst, base, argc, 0, sp);
        if (isOpt) finishOptNullCheck(dst, optBrs, sp);
        return dst;
      }
      if (e->kind == "non_null") {
        uint16_t src = compileExpr(e->left.get());
        emit(OP_ASSERT_NON_NULL, dst, src, 0, 0, sp);
        return dst;
      }
      if (e->kind == "cast") {
        uint16_t src = compileExpr(e->left.get(), dst);
        llvm::StringRef srcTy = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
        if (srcTy == e->type) {
          if (dst != src) emit(OP_MOV, dst, src, 0, 0, sp);
        } else if (e->type == "u8" || e->type == "u16" || e->type == "i8" || e->type == "i16") {
          if (mc.isV3) {
            emit(OP_CONV_SCALAR, dst, src, 0, flatConvScalarCode(e->type, srcTy, "wrap"), sp);
          } else {
            if (e->type == "i8" || e->type == "i16") emit(OP_NARROW_I32, dst, src, 0, 0, sp);
            else if (dst != src) emit(OP_MOV, dst, src, 0, 0, sp);
            emitSubIntWrapIfNeeded(dst, e->type, sp);
          }
        } else if (e->type == "i32") {
          emit(OP_NARROW_I32, dst, src, 0, 0, sp);
        } else if (dst != src) {
          emit(OP_MOV, dst, src, 0, 0, sp);
        }
        return dst;
      }
      if (e->kind == "convert") {
        uint16_t src = compileExpr(e->left.get());
        llvm::StringRef srcTy = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
        if (mc.isV3) {
          if (e->convKind == "reinterpret" && srcTy == "f16" && e->type == "u16") {
            emit(OP_F16_ROUND, dst, src, 0, 1, sp);
          } else if (e->convKind == "reinterpret" && e->type == "f16") {
            emit(OP_F16_ROUND, dst, src, 0, 2, sp);
          } else if (e->type == "f16") {
            emit(OP_F16_ROUND, dst, src, 0, e->convKind == "checked" ? 3 : 0, sp);
          } else {
            int32_t code = flatConvScalarCode(e->type, srcTy, e->convKind);
            emit(OP_CONV_SCALAR, dst, src, 0, code, sp);
          }
        } else {
          if (e->type == "f32") {
            emit(OP_F32_ROUND, dst, src, 0, 0, sp);
          } else if (e->type == "f64" || e->type == "number") {
            uint16_t z = allocReg();
            emit(OP_CONST_F64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
            emit(OP_ADD_DYN, dst, src, z, 0, sp);
          } else if (e->type == "i64" || e->type == "isize" || e->type == "u64" || e->type == "usize") {
            uint16_t z = allocReg();
            emit(OP_CONST_I64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
            emit(OP_ADD_I64, dst, src, z, 0, sp);
          } else if (intWrapImmForType(e->type) != 0) {
            emit(OP_INT_WRAP, dst, src, 0, intWrapImmForType(e->type), sp);
          } else if (e->type == "i32") {
            emit(OP_INT_WRAP, dst, src, 0, 32, sp);
          } else if (e->type == "u32") {
            emit(OP_INT_WRAP, dst, src, 0, -32, sp);
          } else {
            emit(OP_MOV, dst, src, 0, 0, sp);
          }
        }
        return dst;
      }
      if (e->kind == "read_span" || e->kind == "mut_span") {
        uint16_t arr = compileExpr(e->receiver.get());
        uint16_t st = compileExpr(e->args.size() > 0 ? e->args[0].get() : nullptr);
        uint16_t ln = compileExpr(e->args.size() > 1 ? e->args[1].get() : nullptr);
        uint8_t op = (e->kind == "mut_span" && mc.isV3) ? OP_SPAN_MUT_NEW : OP_SPAN_NEW;
        emit(op, dst, arr, st, static_cast<int32_t>(ln), sp);
        spanScopes.back().push_back(dst);
        for (auto &trySpans : tryOwnedSpansStack) trySpans.push_back(dst);
        return dst;
      }
      if (e->kind == "string_view") {
        if (e->op == "byte_length") {
          uint16_t recv = compileExpr(e->receiver ? e->receiver.get() : e->left.get());
          std::pair<size_t, size_t> optBrs{0, 0};
          if (e->optional) optBrs = emitOptNullCheck(recv, sp);
          if (mc.isV3) emit(OP_STR_VIEW_LEN, dst, recv, 0, 0, sp);
          else emit(OP_STR_LEN, dst, recv, 0, 0, sp);
          if (e->optional) finishOptNullCheck(dst, optBrs, sp);
          return dst;
        }
        if (e->op == "byte_at") {
          uint16_t recv = compileExpr(e->receiver ? e->receiver.get() : e->left.get());
          std::pair<size_t, size_t> optBrs{0, 0};
          if (e->optional) optBrs = emitOptNullCheck(recv, sp);
          uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          if (mc.isV3) emit(OP_STR_VIEW_BYTE_AT, dst, recv, idx, 0, sp);
          else emit(OP_STR_CHAR_CODE_AT, dst, recv, idx, 0, sp);
          if (e->optional) finishOptNullCheck(dst, optBrs, sp);
          return dst;
        }
        if (e->op == "to_string") {
          uint16_t src = compileExpr(e->left ? e->left.get() : e->receiver.get());
          emit(OP_MOV, dst, src, 0, 0, sp);
          return dst;
        }
        uint16_t src = compileExpr(e->left ? e->left.get() : e->receiver.get());
        if (mc.isV3) {
          emit(OP_STR_VIEW, dst, src, 0, e->op == "from_string_lossy" ? 1 : 0, sp);
        } else {
          emit(OP_MOV, dst, src, 0, 0, sp);
        }
        return dst;
      }
      if (e->kind == "str_op") {
        if (e->op == "concat" && e->left && e->right) {
          uint16_t l = compileExpr(e->left.get());
          uint16_t r = compileExpr(e->right.get());
          emit(OP_STR_CONCAT, dst, l, r, 0, sp);
          return dst;
        }
        if (e->op == "to_string") {
          uint16_t v = compileExpr(e->left ? e->left.get() : e->receiver.get());
          std::pair<size_t, size_t> optBrs{0, 0};
          if (e->optional) optBrs = emitOptNullCheck(v, sp);
          if (mc.isV3) emit(OP_STR_TO_STRING, dst, v, 0, 0, sp);
          else emit(OP_MOV, dst, v, 0, 0, sp);
          if (e->optional) finishOptNullCheck(dst, optBrs, sp);
          return dst;
        }
        uint16_t s = compileExpr(e->receiver ? e->receiver.get() : e->left.get());
        std::pair<size_t, size_t> optBrs{0, 0};
        if (e->optional) optBrs = emitOptNullCheck(s, sp);
        if (e->op == "concat") {
          emit(OP_MOV, dst, s, 0, 0, sp);
          for (const auto &a : e->args) {
            if (a && a->kind == "spread") {
              uint16_t src = compileExpr(a->left.get());
              uint16_t mark = nextReg;
              uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
              uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg();
              emit(OP_ARRAY_LEN, len, src, 0, 0, sp);
              emit(OP_CONST_I32, idx, 0, 0, 0, sp);
              emit(OP_CONST_I32, one, 0, 0, 1, sp);
              uint32_t hdrPc = curPc();
              emit(OP_FUEL, 0, 2, 0, 0, sp);
              emit(OP_LT_I32, cond, idx, len, 0, sp);
              emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
              size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
              emit(OP_ARRAY_GET, elem, src, idx, 0, sp);
              emit(OP_STR_CONCAT, dst, dst, elem, 0, sp);
              emit(OP_ADD_I32, idx, idx, one, 0, sp);
              emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
              patchJump(brExit, curPc());
              nextReg = mark;
            } else {
              uint16_t part = compileExpr(a.get());
              emit(OP_STR_CONCAT, dst, dst, part, 0, sp);
            }
          }
        } else if (e->op == "length") {
          emit(OP_STR_LEN, dst, s, 0, 0, sp);
        } else if (e->op == "index") {
          uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          emitStringIndexBoundsChecked(dst, s, idx, sp);
        } else if (e->op == "charAt") {
          uint16_t idxRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                                ? compileExpr(e->args[0].get())
                                : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t idx = allocReg(), len = allocReg(), zero = allocReg(), one = allocReg();
          uint16_t cmp = allocReg(), endIdx = allocReg();
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          if (idxRaw == 0xFFFF) {
            emit(OP_MOV, idx, zero, 0, 0, sp);
          } else if (mayBeUndefinedType(e->args[0]->type)) {
            uint16_t uR = allocReg(), isU = allocReg();
            emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
            emit(OP_STRICT_EQ, isU, idxRaw, uR, 0, sp);
            size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
            emit(OP_MOV, idx, idxRaw, 0, 0, sp);
            size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brU, curPc());
            emit(OP_MOV, idx, zero, 0, 0, sp);
            patchJump(brD, curPc());
          } else {
            emit(OP_MOV, idx, idxRaw, 0, 0, sp);
          }
          emit(OP_STR_LEN, len, s, 0, 0, sp);
          emit(OP_LT_I32, cmp, idx, zero, 0, sp);
          size_t brOob1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_GE_I32, cmp, idx, len, 0, sp);
          size_t brOob2 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_ADD_I32, endIdx, idx, one, 0, sp);
          emit(OP_STR_SLICE, dst, s, idx, static_cast<int32_t>(endIdx), sp);
          size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
          uint32_t oobPc = curPc();
          patchJump(brOob1, oobPc);
          patchJump(brOob2, oobPc);
          emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
          patchJump(brDone, curPc());
          nextReg = mark;
        } else if (e->op == "padStart" || e->op == "padEnd") {
          bool isStart = (e->op == "padStart");
          uint16_t targetLen = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t padRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                ? compileExpr(e->args[1].get())
                                : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t pad = allocReg(), sLen = allocReg(), padLen = allocReg();
          uint16_t zero = allocReg(), one = allocReg(), cmp = allocReg(), notCmp = allocReg();
          uint16_t needed = allocReg(), fullReps = allocReg(), rem = allocReg();
          uint16_t acc = allocReg(), k = allocReg(), remSlice = allocReg();
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          if (padRaw == 0xFFFF) {
            emit(OP_CONST_STR, pad, 0, 0, static_cast<int32_t>(mc.internStrUtf8(" ")), sp);
          } else if (mayBeUndefinedType(e->args[1]->type)) {
            uint16_t uR = allocReg(), isU = allocReg();
            emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
            emit(OP_STRICT_EQ, isU, padRaw, uR, 0, sp);
            size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
            emit(OP_MOV, pad, padRaw, 0, 0, sp);
            size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brU, curPc());
            emit(OP_CONST_STR, pad, 0, 0, static_cast<int32_t>(mc.internStrUtf8(" ")), sp);
            patchJump(brD, curPc());
          } else {
            emit(OP_MOV, pad, padRaw, 0, 0, sp);
          }
          emit(OP_STR_LEN, sLen, s, 0, 0, sp);
          emit(OP_STR_LEN, padLen, pad, 0, 0, sp);
          emit(OP_LE_I32, cmp, targetLen, sLen, 0, sp);
          size_t brNoop1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_LE_I32, cmp, padLen, zero, 0, sp);
          size_t brNoop2 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_SUB_I32, needed, targetLen, sLen, 0, sp);
          emit(OP_DIV_I32, fullReps, needed, padLen, 0, sp);
          emit(OP_REM_I32, rem, needed, padLen, 0, sp);
          emit(OP_CONST_STR, acc, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
          emit(OP_MOV, k, zero, 0, 0, sp);
          uint32_t repHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cmp, k, fullReps, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brRepDone = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_STR_CONCAT, acc, acc, pad, 0, sp);
          emit(OP_ADD_I32, k, k, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(repHdr), sp);
          patchJump(brRepDone, curPc());
          emit(OP_GT_I32, cmp, rem, zero, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brNoRem = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_STR_SLICE, remSlice, pad, zero, static_cast<int32_t>(rem), sp);
          emit(OP_STR_CONCAT, acc, acc, remSlice, 0, sp);
          patchJump(brNoRem, curPc());
          if (isStart) emit(OP_STR_CONCAT, dst, acc, s, 0, sp);
          else emit(OP_STR_CONCAT, dst, s, acc, 0, sp);
          size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
          uint32_t noopPc = curPc();
          patchJump(brNoop1, noopPc);
          patchJump(brNoop2, noopPc);
          emit(OP_MOV, dst, s, 0, 0, sp);
          patchJump(brDone, curPc());
          nextReg = mark;
        } else if (e->op == "replace") {
          uint16_t needle = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t rep = compileExpr(e->args.size() > 1 ? e->args[1].get() : nullptr);
          uint16_t mark = nextReg;
          uint16_t sLen = allocReg(), nLen = allocReg(), zero = allocReg(), negOne = allocReg();
          uint16_t found = allocReg(), cmp = allocReg(), endPos = allocReg();
          uint16_t pre = allocReg(), mid = allocReg(), tail = allocReg();
          emit(OP_STR_LEN, sLen, s, 0, 0, sp);
          emit(OP_STR_LEN, nLen, needle, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, negOne, 0, 0, -1, sp);
          emit(OP_STRICT_EQ, cmp, nLen, zero, 0, sp);
          size_t brEmpty = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emitStrIndexOfImpl(found, s, needle, zero, false, false, sp);
          emit(OP_STRICT_EQ, cmp, found, negOne, 0, sp);
          size_t brNotFound = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_STR_SLICE, pre, s, zero, static_cast<int32_t>(found), sp);
          emit(OP_STR_CONCAT, mid, pre, rep, 0, sp);
          emit(OP_ADD_I32, endPos, found, nLen, 0, sp);
          emit(OP_STR_SLICE, tail, s, endPos, static_cast<int32_t>(sLen), sp);
          emit(OP_STR_CONCAT, dst, mid, tail, 0, sp);
          size_t brDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
          patchJump(brEmpty, curPc());
          emit(OP_STR_CONCAT, dst, rep, s, 0, sp);
          size_t brDone2 = emit(OP_BR, 0, 0, 0, 0, sp);
          patchJump(brNotFound, curPc());
          emit(OP_MOV, dst, s, 0, 0, sp);
          uint32_t endPc = curPc();
          patchJump(brDone1, endPc);
          patchJump(brDone2, endPc);
          nextReg = mark;
        } else if (e->op == "replaceAll") {
          uint16_t needle = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t rep = compileExpr(e->args.size() > 1 ? e->args[1].get() : nullptr);
          uint16_t mark = nextReg;
          uint16_t sLen = allocReg(), nLen = allocReg(), zero = allocReg(), one = allocReg(), negOne = allocReg();
          uint16_t pos = allocReg(), nextPos = allocReg(), found = allocReg(), cmp = allocReg(), notCmp = allocReg();
          uint16_t part = allocReg();
          emit(OP_STR_LEN, sLen, s, 0, 0, sp);
          emit(OP_STR_LEN, nLen, needle, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          emit(OP_CONST_I32, negOne, 0, 0, -1, sp);
          emit(OP_STRICT_EQ, cmp, nLen, zero, 0, sp);
          size_t brEmpty = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          // Non-empty needle: replace all non-overlapping matches
          emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
          emit(OP_MOV, pos, zero, 0, 0, sp);
          uint32_t loopHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emitStrIndexOfImpl(found, s, needle, pos, false, false, sp);
          emit(OP_STRICT_EQ, cmp, found, negOne, 0, sp);
          size_t brNotFound = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(found), sp);
          emit(OP_STR_CONCAT, dst, dst, part, 0, sp);
          emit(OP_STR_CONCAT, dst, dst, rep, 0, sp);
          emit(OP_ADD_I32, pos, found, nLen, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(loopHdr), sp);
          patchJump(brNotFound, curPc());
          emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(sLen), sp);
          emit(OP_STR_CONCAT, dst, dst, part, 0, sp);
          size_t brDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
          // Empty needle: insert `rep` at start, between every UTF-16 code unit, and at end
          patchJump(brEmpty, curPc());
          emit(OP_MOV, dst, rep, 0, 0, sp);
          emit(OP_MOV, pos, zero, 0, 0, sp);
          uint32_t chHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cmp, pos, sLen, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brChDone = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_ADD_I32, nextPos, pos, one, 0, sp);
          emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(nextPos), sp);
          emit(OP_STR_CONCAT, dst, dst, part, 0, sp);
          emit(OP_STR_CONCAT, dst, dst, rep, 0, sp);
          emit(OP_MOV, pos, nextPos, 0, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(chHdr), sp);
          uint32_t endPc = curPc();
          patchJump(brDone1, endPc);
          patchJump(brChDone, endPc);
          nextReg = mark;
        } else if (e->op == "charCodeAt") {
          uint16_t idx = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          emit(OP_STR_CHAR_CODE_AT, dst, s, idx, 0, sp);
        } else if (e->op == "slice") {
          uint16_t stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                               ? compileExpr(e->args[0].get())
                               : 0xFFFF;
          uint16_t enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                               ? compileExpr(e->args[1].get())
                               : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t st = allocReg(), en = allocReg();
          if (stRaw == 0xFFFF) {
            emit(OP_CONST_I32, st, 0, 0, 0, sp);
          } else if (mayBeUndefinedType(e->args[0]->type)) {
            uint16_t uR = allocReg(), isU = allocReg();
            emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
            emit(OP_STRICT_EQ, isU, stRaw, uR, 0, sp);
            size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
            emit(OP_MOV, st, stRaw, 0, 0, sp);
            size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brU, curPc());
            emit(OP_CONST_I32, st, 0, 0, 0, sp);
            patchJump(brD, curPc());
          } else {
            emit(OP_MOV, st, stRaw, 0, 0, sp);
          }
          if (enRaw == 0xFFFF) {
            emit(OP_STR_LEN, en, s, 0, 0, sp);
          } else if (mayBeUndefinedType(e->args[1]->type)) {
            uint16_t uR = allocReg(), isU = allocReg();
            emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
            emit(OP_STRICT_EQ, isU, enRaw, uR, 0, sp);
            size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
            emit(OP_MOV, en, enRaw, 0, 0, sp);
            size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brU, curPc());
            emit(OP_STR_LEN, en, s, 0, 0, sp);
            patchJump(brD, curPc());
          } else {
            emit(OP_MOV, en, enRaw, 0, 0, sp);
          }
          emit(OP_STR_SLICE, dst, s, st, static_cast<int32_t>(en), sp);
          nextReg = mark;
        } else if (e->op == "substring") {
          uint16_t stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                               ? compileExpr(e->args[0].get())
                               : 0xFFFF;
          uint16_t enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                               ? compileExpr(e->args[1].get())
                               : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), zero = allocReg(), st = allocReg(), en = allocReg();
          emit(OP_STR_LEN, len, s, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          if (stRaw == 0xFFFF) emit(OP_MOV, st, zero, 0, 0, sp);
          else emitClampStrPos(st, stRaw, e->args[0]->type, len, zero, sp);
          if (enRaw == 0xFFFF) emit(OP_MOV, en, len, 0, 0, sp);
          else emitClampStrPos(en, enRaw, e->args[1]->type, len, len, sp);
          uint16_t cmp = allocReg(), notCmp = allocReg(), tmp = allocReg();
          emit(OP_GT_I32, cmp, st, en, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brOk = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_MOV, tmp, st, 0, 0, sp);
          emit(OP_MOV, st, en, 0, 0, sp);
          emit(OP_MOV, en, tmp, 0, 0, sp);
          patchJump(brOk, curPc());
          emit(OP_STR_SLICE, dst, s, st, static_cast<int32_t>(en), sp);
          nextReg = mark;
        } else if (e->op == "repeat") {
          uint16_t cnt = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t mark = nextReg;
          uint16_t zero = allocReg(), one = allocReg(), iReg = allocReg();
          uint16_t cmp = allocReg(), notCmp = allocReg();
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_LT_I32, cmp, cnt, zero, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brNonNeg = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          // Trap r01-t-bounds on negative repeat count!
          uint16_t trapTmp = allocReg();
          emit(OP_STR_CHAR_CODE_AT, trapTmp, s, cnt, 0, sp);
          patchJump(brNonNeg, curPc());
          emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
          emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cmp, iReg, cnt, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_STR_CONCAT, dst, dst, s, 0, sp);
          emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brExit, curPc());
          nextReg = mark;
        } else if (e->op == "startsWith") {
          uint16_t q = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t posRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                ? compileExpr(e->args[1].get())
                                : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t sLen = allocReg(), qLen = allocReg(), zero = allocReg(), one = allocReg();
          uint16_t st = allocReg(), rem = allocReg(), kReg = allocReg(), idx = allocReg();
          uint16_t cmp = allocReg(), notCmp = allocReg(), c1 = allocReg(), c2 = allocReg();
          emit(OP_STR_LEN, sLen, s, 0, 0, sp);
          emit(OP_STR_LEN, qLen, q, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          if (posRaw == 0xFFFF) emit(OP_MOV, st, zero, 0, 0, sp);
          else emitClampStrPos(st, posRaw, e->args[1]->type, sLen, zero, sp);
          emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
          emit(OP_SUB_I32, rem, sLen, st, 0, sp);
          emit(OP_GT_I32, cmp, qLen, rem, 0, sp);
          size_t brTooLong = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_CONST_I32, kReg, 0, 0, 0, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cmp, kReg, qLen, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brMatched = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_ADD_I32, idx, st, kReg, 0, sp);
          emit(OP_STR_CHAR_CODE_AT, c1, s, idx, 0, sp);
          emit(OP_STR_CHAR_CODE_AT, c2, q, kReg, 0, sp);
          emit(OP_STRICT_EQ, cmp, c1, c2, 1, sp);
          size_t brMismatch = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brMatched, curPc());
          emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
          uint32_t donePc = curPc();
          patchJump(brTooLong, donePc);
          patchJump(brMismatch, donePc);
          nextReg = mark;
        } else if (e->op == "endsWith") {
          uint16_t q = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t endRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                ? compileExpr(e->args[1].get())
                                : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t sLen = allocReg(), qLen = allocReg(), one = allocReg();
          uint16_t en = allocReg(), st = allocReg(), kReg = allocReg(), idx = allocReg();
          uint16_t cmp = allocReg(), notCmp = allocReg(), c1 = allocReg(), c2 = allocReg();
          emit(OP_STR_LEN, sLen, s, 0, 0, sp);
          emit(OP_STR_LEN, qLen, q, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          if (endRaw == 0xFFFF) emit(OP_MOV, en, sLen, 0, 0, sp);
          else emitClampStrPos(en, endRaw, e->args[1]->type, sLen, sLen, sp);
          emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
          emit(OP_GT_I32, cmp, qLen, en, 0, sp);
          size_t brTooLong = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_SUB_I32, st, en, qLen, 0, sp);
          emit(OP_CONST_I32, kReg, 0, 0, 0, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cmp, kReg, qLen, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brMatched = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_ADD_I32, idx, st, kReg, 0, sp);
          emit(OP_STR_CHAR_CODE_AT, c1, s, idx, 0, sp);
          emit(OP_STR_CHAR_CODE_AT, c2, q, kReg, 0, sp);
          emit(OP_STRICT_EQ, cmp, c1, c2, 1, sp);
          size_t brMismatch = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brMatched, curPc());
          emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
          uint32_t donePc = curPc();
          patchJump(brTooLong, donePc);
          patchJump(brMismatch, donePc);
          nextReg = mark;
        } else if (e->op == "includes" || e->op == "indexOf" || e->op == "lastIndexOf") {
          uint16_t q = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t posRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                ? compileExpr(e->args[1].get())
                                : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t sLen = allocReg(), defPos = allocReg(), startPos = allocReg();
          emit(OP_STR_LEN, sLen, s, 0, 0, sp);
          bool isLast = (e->op == "lastIndexOf");
          if (isLast) emit(OP_MOV, defPos, sLen, 0, 0, sp);
          else emit(OP_CONST_I32, defPos, 0, 0, 0, sp);
          if (posRaw == 0xFFFF) emit(OP_MOV, startPos, defPos, 0, 0, sp);
          else emitClampStrPos(startPos, posRaw, e->args[1]->type, sLen, defPos, sp);
          emitStrIndexOfImpl(dst, s, q, startPos, e->op == "includes", isLast, sp);
          nextReg = mark;
        } else if (e->op == "trim") {
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), st = allocReg(), en = allocReg(), one = allocReg();
          uint16_t cmp = allocReg(), notCmp = allocReg(), ch = allocReg(), idx = allocReg();
          uint16_t cSp = allocReg(), cLo = allocReg(), cHi = allocReg(), tmp1 = allocReg(), tmp2 = allocReg();
          emit(OP_STR_LEN, len, s, 0, 0, sp);
          emit(OP_CONST_I32, st, 0, 0, 0, sp);
          emit(OP_MOV, en, len, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          emit(OP_CONST_I32, cSp, 0, 0, 0x20, sp);
          emit(OP_CONST_I32, cLo, 0, 0, 0x09, sp);
          emit(OP_CONST_I32, cHi, 0, 0, 0x0D, sp);
          // Trim leading ASCII whitespace (0x20, 0x09..0x0D)
          uint32_t leadHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cmp, st, len, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brLeadEnd = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_STR_CHAR_CODE_AT, ch, s, st, 0, sp);
          emit(OP_STRICT_EQ, cmp, ch, cSp, 0, sp);
          size_t brLeadWs1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_GE_I32, tmp1, ch, cLo, 0, sp);
          emit(OP_BOOL_NOT, notCmp, tmp1, 0, 0, sp);
          size_t brLeadBreak1 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_LE_I32, tmp2, ch, cHi, 0, sp);
          emit(OP_BOOL_NOT, notCmp, tmp2, 0, 0, sp);
          size_t brLeadBreak2 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          patchJump(brLeadWs1, curPc());
          emit(OP_ADD_I32, st, st, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(leadHdr), sp);
          uint32_t leadDone = curPc();
          patchJump(brLeadEnd, leadDone);
          patchJump(brLeadBreak1, leadDone);
          patchJump(brLeadBreak2, leadDone);
          // Trim trailing ASCII whitespace
          uint32_t trailHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_GT_I32, cmp, en, st, 0, sp);
          emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
          size_t brTrailEnd = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_SUB_I32, idx, en, one, 0, sp);
          emit(OP_STR_CHAR_CODE_AT, ch, s, idx, 0, sp);
          emit(OP_STRICT_EQ, cmp, ch, cSp, 0, sp);
          size_t brTrailWs1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_GE_I32, tmp1, ch, cLo, 0, sp);
          emit(OP_BOOL_NOT, notCmp, tmp1, 0, 0, sp);
          size_t brTrailBreak1 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          emit(OP_LE_I32, tmp2, ch, cHi, 0, sp);
          emit(OP_BOOL_NOT, notCmp, tmp2, 0, 0, sp);
          size_t brTrailBreak2 = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
          patchJump(brTrailWs1, curPc());
          emit(OP_MOV, en, idx, 0, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(trailHdr), sp);
          uint32_t trailDone = curPc();
          patchJump(brTrailEnd, trailDone);
          patchJump(brTrailBreak1, trailDone);
          patchJump(brTrailBreak2, trailDone);
          emit(OP_STR_SLICE, dst, s, st, static_cast<int32_t>(en), sp);
          nextReg = mark;
        } else if (e->op == "toUpperCase") {
          emit(OP_STR_TO_CASE, dst, s, 0, 1, sp);
        } else if (e->op == "toLowerCase") {
          emit(OP_STR_TO_CASE, dst, s, 0, 0, sp);
        } else if (e->op == "split") {
          uint16_t sep = (!e->args.empty() && e->args[0] && e->args[0]->kind != "undef")
                             ? compileExpr(e->args[0].get())
                             : 0xFFFF;
          emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
          if (sep == 0xFFFF) {
            emitArrayPushVal(dst, dst, s, sp);
          } else {
            uint16_t mark = nextReg;
            uint16_t sLen = allocReg(), sepLen = allocReg(), zero = allocReg(), one = allocReg();
            uint16_t pos = allocReg(), found = allocReg(), nextPos = allocReg(), part = allocReg();
            uint16_t cmp = allocReg(), notCmp = allocReg(), negOne = allocReg(), pushTmp = allocReg();
            emit(OP_STR_LEN, sLen, s, 0, 0, sp);
            emit(OP_STR_LEN, sepLen, sep, 0, 0, sp);
            emit(OP_CONST_I32, zero, 0, 0, 0, sp);
            emit(OP_CONST_I32, one, 0, 0, 1, sp);
            emit(OP_CONST_I32, negOne, 0, 0, -1, sp);
            emit(OP_STRICT_EQ, cmp, sepLen, zero, 0, sp);
            size_t brEmptySep = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
            // Non-empty separator loop
            emit(OP_MOV, pos, zero, 0, 0, sp);
            uint32_t loopHdr = curPc();
            emit(OP_FUEL, 0, 2, 0, 0, sp);
            emitStrIndexOfImpl(found, s, sep, pos, false, false, sp);
            emit(OP_STRICT_EQ, cmp, found, negOne, 0, sp);
            size_t brNotFound = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
            emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(found), sp);
            emitArrayPushVal(pushTmp, dst, part, sp);
            emit(OP_ADD_I32, pos, found, sepLen, 0, sp);
            emit(OP_BR, 0, 0, 0, static_cast<int32_t>(loopHdr), sp);
            patchJump(brNotFound, curPc());
            emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(sLen), sp);
            emitArrayPushVal(pushTmp, dst, part, sp);
            size_t brDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
            // Empty separator: split into single UTF-16 code units
            patchJump(brEmptySep, curPc());
            emit(OP_MOV, pos, zero, 0, 0, sp);
            uint32_t charHdr = curPc();
            emit(OP_FUEL, 0, 2, 0, 0, sp);
            emit(OP_LT_I32, cmp, pos, sLen, 0, sp);
            emit(OP_BOOL_NOT, notCmp, cmp, 0, 0, sp);
            size_t brCharDone = emit(OP_COND_BR, 0, notCmp, 0, 0, sp);
            emit(OP_ADD_I32, nextPos, pos, one, 0, sp);
            emit(OP_STR_SLICE, part, s, pos, static_cast<int32_t>(nextPos), sp);
            emitArrayPushVal(pushTmp, dst, part, sp);
            emit(OP_MOV, pos, nextPos, 0, 0, sp);
            emit(OP_BR, 0, 0, 0, static_cast<int32_t>(charHdr), sp);
            uint32_t donePc = curPc();
            patchJump(brDone1, donePc);
            patchJump(brCharDone, donePc);
            nextReg = mark;
          }
        } else {
          error = "r05-bytecode-unsupported-expr: unsupported string op '" + e->op + "'";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        }
        if (e->optional) finishOptNullCheck(dst, optBrs, sp);
        return dst;
      }
      if (e->kind == "arr_op") {
        uint16_t arr = compileExpr(e->receiver.get());
        std::pair<size_t, size_t> optBrs{0, 0};
        if (e->optional) optBrs = emitOptNullCheck(arr, sp);
        std::string arrElemTy = e->receiver ? unwrapArrayElemType(e->receiver->type) : "";
        if (e->op == "length") {
          emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
        } else if (e->op == "push") {
          if (e->args.empty()) {
            emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
          } else {
            for (const auto &a : e->args) {
              if (a && a->kind == "spread") {
                uint16_t src = compileExpr(a->left.get());
                emitArrayCopyInto(arr, src, sp);
                emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
              } else {
                uint16_t val = compileExpr(a.get());
                emitArrayPushVal(dst, arr, val, sp);
              }
            }
          }
        } else if (e->op == "pop") {
          if (mc.isV3) {
            emit(OP_ARRAY_POP, dst, arr, 0, 0, sp);
          } else {
            uint16_t mark = nextReg;
            uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), last = allocReg(), isEmpty = allocReg();
            emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
            emit(OP_CONST_I32, zero, 0, 0, 0, sp);
            emit(OP_LE_I32, isEmpty, len, zero, 0, sp);
            size_t brEmpty = emit(OP_COND_BR, 0, isEmpty, 0, 0, sp);
            emit(OP_CONST_I32, one, 0, 0, 1, sp);
            emit(OP_SUB_I32, last, len, one, 0, sp);
            emit(OP_ARRAY_GET, dst, arr, last, 0, sp);
            emit(OP_ARRAY_RESIZE, 0xFFFF, arr, last, 0, sp);
            size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brEmpty, curPc());
            emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
            patchJump(brDone, curPc());
            nextReg = mark;
          }
        } else if (e->op == "includes" || e->op == "indexOf") {
          bool isInc = (e->op == "includes");
          uint16_t val = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t fromRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                 ? compileExpr(e->args[1].get())
                                 : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), idx = allocReg();
          uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), eq = allocReg();
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          if (fromRaw == 0xFFFF) emit(OP_MOV, idx, zero, 0, 0, sp);
          else emitClampArrIndex(idx, fromRaw, e->args[1]->type, len, zero, sp);
          if (isInc) emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
          else emit(OP_CONST_I32, dst, 0, 0, -1, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
          llvm::StringRef valTy = (!e->args.empty() && e->args[0]) ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("");
          emitStrictEqNumericSafe(eq, elem, val, arrElemTy, valTy, false, isInc, sp);
          size_t brFound = emit(OP_COND_BR, 0, eq, 0, 0, sp);
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brFound, curPc());
          if (isInc) emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
          else emit(OP_MOV, dst, idx, 0, 0, sp);
          patchJump(brExit, curPc());
          nextReg = mark;
        } else if (e->op == "lastIndexOf") {
          uint16_t val = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t fromRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                                 ? compileExpr(e->args[1].get())
                                 : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), lastIdx = allocReg(), idx = allocReg();
          uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), eq = allocReg();
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          emit(OP_CONST_I32, dst, 0, 0, -1, sp);
          emit(OP_LE_I32, cond, len, zero, 0, sp);
          size_t brEmpty = emit(OP_COND_BR, 0, cond, 0, 0, sp);
          emit(OP_SUB_I32, lastIdx, len, one, 0, sp);
          if (fromRaw == 0xFFFF) {
            emit(OP_MOV, idx, lastIdx, 0, 0, sp);
          } else {
            size_t brFromUndef = SIZE_MAX;
            if (mayBeUndefinedType(e->args[1]->type)) {
              uint16_t uR = allocReg(), isU = allocReg();
              emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
              emit(OP_STRICT_EQ, isU, fromRaw, uR, 0, sp);
              brFromUndef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
            }
            emit(OP_LT_I32, cond, fromRaw, zero, 0, sp);
            size_t brNeg = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            emit(OP_GT_I32, cond, fromRaw, lastIdx, 0, sp);
            size_t brTooHi = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            emit(OP_MOV, idx, fromRaw, 0, 0, sp);
            size_t brD1 = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brTooHi, curPc());
            emit(OP_MOV, idx, lastIdx, 0, 0, sp);
            size_t brD2 = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brNeg, curPc());
            emit(OP_ADD_I32, idx, len, fromRaw, 0, sp);
            size_t brD3 = emit(OP_BR, 0, 0, 0, 0, sp);
            if (brFromUndef != SIZE_MAX) {
              patchJump(brFromUndef, curPc());
              emit(OP_MOV, idx, lastIdx, 0, 0, sp);
            }
            uint32_t joinPc = curPc();
            patchJump(brD1, joinPc);
            patchJump(brD2, joinPc);
            patchJump(brD3, joinPc);
          }
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_GE_I32, cond, idx, zero, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
          llvm::StringRef valTy = (!e->args.empty() && e->args[0]) ? llvm::StringRef(e->args[0]->type) : llvm::StringRef("");
          emitStrictEqNumericSafe(eq, elem, val, arrElemTy, valTy, false, false, sp);
          size_t brFound = emit(OP_COND_BR, 0, eq, 0, 0, sp);
          emit(OP_SUB_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brFound, curPc());
          emit(OP_MOV, dst, idx, 0, 0, sp);
          uint32_t endPc = curPc();
          patchJump(brEmpty, endPc);
          patchJump(brExit, endPc);
          nextReg = mark;
        } else if (e->op == "fill") {
          uint16_t val = compileExpr(!e->args.empty() ? e->args[0].get() : nullptr);
          uint16_t stRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                               ? compileExpr(e->args[1].get())
                               : 0xFFFF;
          uint16_t enRaw = (e->args.size() > 2 && e->args[2] && e->args[2]->kind != "undef")
                               ? compileExpr(e->args[2].get())
                               : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), zero = allocReg(), one = allocReg();
          uint16_t st = allocReg(), en = allocReg(), cond = allocReg(), notCond = allocReg();
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          if (stRaw == 0xFFFF) emit(OP_MOV, st, zero, 0, 0, sp);
          else emitClampArrIndex(st, stRaw, e->args[1]->type, len, zero, sp);
          if (enRaw == 0xFFFF) emit(OP_MOV, en, len, 0, 0, sp);
          else emitClampArrIndex(en, enRaw, e->args[2]->type, len, len, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, st, en, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_SET, val, arr, st, 0, sp);
          emit(OP_ADD_I32, st, st, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brExit, curPc());
          emit(OP_MOV, dst, arr, 0, 0, sp);
          nextReg = mark;
        } else if (e->op == "slice") {
          uint16_t stRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                               ? compileExpr(e->args[0].get())
                               : 0xFFFF;
          uint16_t enRaw = (e->args.size() > 1 && e->args[1] && e->args[1]->kind != "undef")
                               ? compileExpr(e->args[1].get())
                               : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), zero = allocReg(), one = allocReg();
          uint16_t st = allocReg(), en = allocReg(), cond = allocReg(), notCond = allocReg(), elem = allocReg();
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          if (stRaw == 0xFFFF) emit(OP_MOV, st, zero, 0, 0, sp);
          else emitClampArrIndex(st, stRaw, e->args[0]->type, len, zero, sp);
          if (enRaw == 0xFFFF) emit(OP_MOV, en, len, 0, 0, sp);
          else emitClampArrIndex(en, enRaw, e->args[1]->type, len, len, sp);
          emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, st, en, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, elem, arr, st, 0, sp);
          emitArrayPushVal(0xFFFF, dst, elem, sp);
          emit(OP_ADD_I32, st, st, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brExit, curPc());
          nextReg = mark;
        } else if (e->op == "concat") {
          emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
          emitArrayCopyInto(dst, arr, sp);
          auto emitAppendConcatItem = [&](uint16_t itemReg, llvm::StringRef itemTy) {
            if (isStaticPureArrayType(itemTy)) {
              emitArrayCopyInto(dst, itemReg, sp);
            } else if (mayContainArrayType(itemTy)) {
              uint16_t mark = nextReg;
              uint16_t isArr = allocReg(), notArr = allocReg();
              emitIsRuntimeArray(isArr, itemReg, sp);
              emit(OP_BOOL_NOT, notArr, isArr, 0, 0, sp);
              size_t brPush = emit(OP_COND_BR, 0, notArr, 0, 0, sp);
              emitArrayCopyInto(dst, itemReg, sp);
              size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
              patchJump(brPush, curPc());
              emitArrayPushVal(0xFFFF, dst, itemReg, sp);
              patchJump(brDone, curPc());
              nextReg = mark;
            } else {
              emitArrayPushVal(0xFFFF, dst, itemReg, sp);
            }
          };
          for (const auto &a : e->args) {
            if (a && a->kind == "spread") {
              uint16_t src = compileExpr(a->left.get());
              std::string spreadElemTy = a->left ? unwrapArrayElemType(a->left->type) : "";
              if (!mayContainArrayType(spreadElemTy)) {
                emitArrayCopyInto(dst, src, sp);
              } else {
                uint16_t mark = nextReg;
                uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
                uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg();
                emit(OP_ARRAY_LEN, len, src, 0, 0, sp);
                emit(OP_CONST_I32, idx, 0, 0, 0, sp);
                emit(OP_CONST_I32, one, 0, 0, 1, sp);
                uint32_t hdrPc = curPc();
                emit(OP_FUEL, 0, 2, 0, 0, sp);
                emit(OP_LT_I32, cond, idx, len, 0, sp);
                emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
                size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
                emit(OP_ARRAY_GET, elem, src, idx, 0, sp);
                emitAppendConcatItem(elem, spreadElemTy);
                emit(OP_ADD_I32, idx, idx, one, 0, sp);
                emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
                patchJump(brExit, curPc());
                nextReg = mark;
              }
            } else {
              uint16_t item = compileExpr(a.get());
              emitAppendConcatItem(item, a ? llvm::StringRef(a->type) : llvm::StringRef(""));
            }
          }
        } else if (e->op == "reverse") {
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), one = allocReg(), half = allocReg();
          uint16_t iReg = allocReg(), jReg = allocReg(), cond = allocReg(), notCond = allocReg();
          uint16_t aVal = allocReg(), bVal = allocReg();
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          emit(OP_SHR_I32, half, len, one, 0, sp);
          emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
          emit(OP_SUB_I32, jReg, len, one, 0, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, iReg, half, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, aVal, arr, iReg, 0, sp);
          emit(OP_ARRAY_GET, bVal, arr, jReg, 0, sp);
          emit(OP_ARRAY_SET, bVal, arr, iReg, 0, sp);
          emit(OP_ARRAY_SET, aVal, arr, jReg, 0, sp);
          emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
          emit(OP_SUB_I32, jReg, jReg, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brExit, curPc());
          emit(OP_MOV, dst, arr, 0, 0, sp);
          nextReg = mark;
        } else if (e->op == "shift") {
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), last = allocReg();
          uint16_t iReg = allocReg(), nxt = allocReg(), cond = allocReg(), notCond = allocReg(), val = allocReg();
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_LE_I32, cond, len, zero, 0, sp);
          size_t brEmpty = emit(OP_COND_BR, 0, cond, 0, 0, sp);
          emit(OP_ARRAY_GET, dst, arr, zero, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          emit(OP_SUB_I32, last, len, one, 0, sp);
          emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, iReg, last, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brShiftDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ADD_I32, nxt, iReg, one, 0, sp);
          emit(OP_ARRAY_GET, val, arr, nxt, 0, sp);
          emit(OP_ARRAY_SET, val, arr, iReg, 0, sp);
          emit(OP_MOV, iReg, nxt, 0, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brShiftDone, curPc());
          emit(OP_ARRAY_RESIZE, 0xFFFF, arr, last, 0, sp);
          size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
          patchJump(brEmpty, curPc());
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          patchJump(brDone, curPc());
          nextReg = mark;
        } else if (e->op == "unshift") {
          if (e->args.empty()) {
            emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
          } else {
            uint16_t prefix = allocReg();
            emit(OP_ARRAY_NEW, prefix, 0, 0, 0, sp);
            for (const auto &a : e->args) {
              if (a && a->kind == "spread") {
                uint16_t src = compileExpr(a->left.get());
                emitArrayCopyInto(prefix, src, sp);
              } else {
                uint16_t val = compileExpr(a.get());
                emitArrayPushVal(0xFFFF, prefix, val, sp);
              }
            }
            uint16_t mark = nextReg;
            uint16_t kReg = allocReg(), oldLen = allocReg(), zero = allocReg(), one = allocReg();
            uint16_t iReg = allocReg(), dIdx = allocReg(), cond = allocReg(), notCond = allocReg();
            uint16_t val = allocReg(), uVal = allocReg();
            emit(OP_ARRAY_LEN, kReg, prefix, 0, 0, sp);
            emit(OP_ARRAY_LEN, oldLen, arr, 0, 0, sp);
            emit(OP_CONST_I32, zero, 0, 0, 0, sp);
            emit(OP_CONST_I32, one, 0, 0, 1, sp);
            emit(OP_LE_I32, cond, kReg, zero, 0, sp);
            size_t brNoItems = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            // 1. Grow arr by k elements via push(undef)
            emit(OP_CONST_UNDEF, uVal, 0, 0, 0, sp);
            emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
            uint32_t growHdr = curPc();
            emit(OP_FUEL, 0, 2, 0, 0, sp);
            emit(OP_LT_I32, cond, iReg, kReg, 0, sp);
            emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
            size_t brGrowDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
            emitArrayPushVal(0xFFFF, arr, uVal, sp);
            emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
            emit(OP_BR, 0, 0, 0, static_cast<int32_t>(growHdr), sp);
            patchJump(brGrowDone, curPc());
            // 2. Shift old elements right by k (from back to front)
            emit(OP_SUB_I32, iReg, oldLen, one, 0, sp);
            uint32_t shiftHdr = curPc();
            emit(OP_FUEL, 0, 2, 0, 0, sp);
            emit(OP_GE_I32, cond, iReg, zero, 0, sp);
            emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
            size_t brShiftDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
            emit(OP_ARRAY_GET, val, arr, iReg, 0, sp);
            emit(OP_ADD_I32, dIdx, iReg, kReg, 0, sp);
            emit(OP_ARRAY_SET, val, arr, dIdx, 0, sp);
            emit(OP_SUB_I32, iReg, iReg, one, 0, sp);
            emit(OP_BR, 0, 0, 0, static_cast<int32_t>(shiftHdr), sp);
            patchJump(brShiftDone, curPc());
            // 3. Copy prefix[0..k-1] into arr[0..k-1]
            emit(OP_CONST_I32, iReg, 0, 0, 0, sp);
            uint32_t copyHdr = curPc();
            emit(OP_FUEL, 0, 2, 0, 0, sp);
            emit(OP_LT_I32, cond, iReg, kReg, 0, sp);
            emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
            size_t brCopyDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
            emit(OP_ARRAY_GET, val, prefix, iReg, 0, sp);
            emit(OP_ARRAY_SET, val, arr, iReg, 0, sp);
            emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
            emit(OP_BR, 0, 0, 0, static_cast<int32_t>(copyHdr), sp);
            patchJump(brCopyDone, curPc());
            patchJump(brNoItems, curPc());
            emit(OP_ARRAY_LEN, dst, arr, 0, 0, sp);
            nextReg = mark;
          }
        } else if (e->op == "map" || e->op == "filter" || e->op == "find" || e->op == "findIndex" ||
                   e->op == "every" || e->op == "some" || e->op == "forEach") {
          const HirExpr *cbExpr = !e->args.empty() ? e->args[0].get() : nullptr;
          uint16_t cbReg = compileExpr(cbExpr);
          uint16_t cbArity = resolveCallbackArity(cbExpr, mc.prog, 1, 3);
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
          uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), cbRes = allocReg();
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, idx, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          if (e->op == "map" || e->op == "filter") emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
          else if (e->op == "findIndex") emit(OP_CONST_I32, dst, 0, 0, -1, sp);
          else if (e->op == "every") emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
          else if (e->op == "some") emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
          else emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);

          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
          emitInvokeCallbackReg(cbRes, cbReg, cbArity, {elem, idx, arr}, sp);

          size_t brShortCircuit = SIZE_MAX;
          if (e->op == "map") {
            emitArrayPushVal(0xFFFF, dst, cbRes, sp);
          } else if (e->op == "filter") {
            uint16_t notKeep = allocReg();
            emit(OP_BOOL_NOT, notKeep, cbRes, 0, 0, sp);
            size_t brSkip = emit(OP_COND_BR, 0, notKeep, 0, 0, sp);
            emitArrayPushVal(0xFFFF, dst, elem, sp);
            patchJump(brSkip, curPc());
          } else if (e->op == "find") {
            uint16_t notHit = allocReg();
            emit(OP_BOOL_NOT, notHit, cbRes, 0, 0, sp);
            size_t brCont = emit(OP_COND_BR, 0, notHit, 0, 0, sp);
            emit(OP_MOV, dst, elem, 0, 0, sp);
            brShortCircuit = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brCont, curPc());
          } else if (e->op == "findIndex") {
            uint16_t notHit = allocReg();
            emit(OP_BOOL_NOT, notHit, cbRes, 0, 0, sp);
            size_t brCont = emit(OP_COND_BR, 0, notHit, 0, 0, sp);
            emit(OP_MOV, dst, idx, 0, 0, sp);
            brShortCircuit = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brCont, curPc());
          } else if (e->op == "every") {
            uint16_t notOk = allocReg();
            emit(OP_BOOL_NOT, notOk, cbRes, 0, 0, sp);
            size_t brFail = emit(OP_COND_BR, 0, notOk, 0, 0, sp);
            size_t brNext = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brFail, curPc());
            emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
            brShortCircuit = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brNext, curPc());
          } else if (e->op == "some") {
            size_t brHit = emit(OP_COND_BR, 0, cbRes, 0, 0, sp);
            size_t brNext = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brHit, curPc());
            emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
            brShortCircuit = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brNext, curPc());
          }
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          uint32_t exitPc = curPc();
          patchJump(brExit, exitPc);
          if (brShortCircuit != SIZE_MAX) patchJump(brShortCircuit, exitPc);
          nextReg = mark;
        } else if (e->op == "reduce") {
          const HirExpr *cbExpr = !e->args.empty() ? e->args[0].get() : nullptr;
          uint16_t cbReg = compileExpr(cbExpr);
          uint16_t cbArity = resolveCallbackArity(cbExpr, mc.prog, 2, 4);
          bool hasInit = (e->args.size() >= 2 && e->args[1] != nullptr);
          if (hasInit) {
            compileExpr(e->args[1].get(), dst);
          }
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
          uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg();
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          if (hasInit) {
            emit(OP_CONST_I32, idx, 0, 0, 0, sp);
          } else {
            uint16_t zero = allocReg();
            emit(OP_CONST_I32, zero, 0, 0, 0, sp);
            // Traps r01-t-bounds if array is empty!
            emit(OP_ARRAY_GET, dst, arr, zero, 0, sp);
            emit(OP_CONST_I32, idx, 0, 0, 1, sp);
          }
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
          emitInvokeCallbackReg(dst, cbReg, cbArity, {dst, elem, idx, arr}, sp);
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brExit, curPc());
          nextReg = mark;
        } else if (e->op == "join") {
          uint16_t sepRaw = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                                ? compileExpr(e->args[0].get())
                                : 0xFFFF;
          uint16_t mark = nextReg;
          uint16_t sep = allocReg(), len = allocReg(), idx = allocReg(), zero = allocReg(), one = allocReg();
          uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), elemStr = allocReg();
          if (sepRaw == 0xFFFF) {
            emit(OP_CONST_STR, sep, 0, 0, static_cast<int32_t>(mc.internStrUtf8(",")), sp);
          } else if (mayBeUndefinedType(e->args[0]->type)) {
            uint16_t uR = allocReg(), isU = allocReg();
            emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
            emit(OP_STRICT_EQ, isU, sepRaw, uR, 0, sp);
            size_t brU = emit(OP_COND_BR, 0, isU, 0, 0, sp);
            emit(OP_MOV, sep, sepRaw, 0, 0, sp);
            size_t brD = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brU, curPc());
            emit(OP_CONST_STR, sep, 0, 0, static_cast<int32_t>(mc.internStrUtf8(",")), sp);
            patchJump(brD, curPc());
          } else {
            emit(OP_MOV, sep, sepRaw, 0, 0, sp);
          }
          emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          emit(OP_CONST_I32, idx, 0, 0, 0, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          // if (idx > 0) dst = dst + sep;
          emit(OP_GT_I32, cond, idx, zero, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brNoSep = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_STR_CONCAT, dst, dst, sep, 0, sp);
          patchJump(brNoSep, curPc());
          emit(OP_ARRAY_GET, elem, arr, idx, 0, sp);
          // Skip null/undefined elements (JS Array.prototype.join renders null/undefined as "")
          std::pair<size_t, size_t> elemNullBrs{0, 0};
          bool checkElemNull = mayBeNullishType(arrElemTy);
          if (checkElemNull) elemNullBrs = emitOptNullCheck(elem, sp);
          if (arrElemTy == "string") {
            emit(OP_STR_CONCAT, dst, dst, elem, 0, sp);
          } else if (mc.isV3) {
            emit(OP_STR_TO_STRING, elemStr, elem, 0, 0, sp);
            emit(OP_STR_CONCAT, dst, dst, elemStr, 0, sp);
          } else {
            emit(OP_STR_CONCAT, dst, dst, elem, 0, sp);
          }
          if (checkElemNull) {
            uint32_t afterElemPc = curPc();
            patchJump(elemNullBrs.first, afterElemPc);
            patchJump(elemNullBrs.second, afterElemPc);
          }
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brExit, curPc());
          nextReg = mark;
        } else if (e->op == "splice") {
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), zero = allocReg(), one = allocReg();
          uint16_t startReg = allocReg(), delReg = allocReg(), maxDel = allocReg();
          uint16_t cond = allocReg(), notCond = allocReg(), idx = allocReg(), tmpIdx = allocReg(), dstIdx = allocReg();
          uint16_t elem = allocReg(), uVal = allocReg(), ins = allocReg(), insLen = allocReg();
          uint16_t tailStart = allocReg(), tailLen = allocReg(), newLen = allocReg(), diff = allocReg();
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
          if (e->args.empty()) {
            emit(OP_MOV, startReg, len, 0, 0, sp);
            emit(OP_MOV, delReg, zero, 0, 0, sp);
          } else {
            uint16_t stRaw = compileExpr(e->args[0].get());
            emit(OP_LT_I32, cond, stRaw, zero, 0, sp);
            size_t brNeg = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            emit(OP_GT_I32, cond, stRaw, len, 0, sp);
            size_t brGt = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            emit(OP_MOV, startReg, stRaw, 0, 0, sp);
            size_t brSt1 = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brGt, curPc());
            emit(OP_MOV, startReg, len, 0, 0, sp);
            size_t brSt2 = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brNeg, curPc());
            emit(OP_ADD_I32, startReg, len, stRaw, 0, sp);
            emit(OP_LT_I32, cond, startReg, zero, 0, sp);
            emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
            size_t brStOk = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
            emit(OP_MOV, startReg, zero, 0, 0, sp);
            uint32_t stDone = curPc();
            patchJump(brSt1, stDone);
            patchJump(brSt2, stDone);
            patchJump(brStOk, stDone);

            emit(OP_SUB_I32, maxDel, len, startReg, 0, sp);
            if (e->args.size() < 2 || !e->args[1] || e->args[1]->kind == "undef") {
              emit(OP_MOV, delReg, maxDel, 0, 0, sp);
            } else {
              uint16_t dRaw = compileExpr(e->args[1].get());
              size_t brDelUndef = SIZE_MAX;
              if (mayBeUndefinedType(e->args[1]->type)) {
                uint16_t uR = allocReg(), isU = allocReg();
                emit(OP_CONST_UNDEF, uR, 0, 0, 0, sp);
                emit(OP_STRICT_EQ, isU, dRaw, uR, 0, sp);
                brDelUndef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
              }
              emit(OP_LT_I32, cond, dRaw, zero, 0, sp);
              size_t brDelNeg = emit(OP_COND_BR, 0, cond, 0, 0, sp);
              emit(OP_GT_I32, cond, dRaw, maxDel, 0, sp);
              size_t brDelGt = emit(OP_COND_BR, 0, cond, 0, 0, sp);
              emit(OP_MOV, delReg, dRaw, 0, 0, sp);
              size_t brD1 = emit(OP_BR, 0, 0, 0, 0, sp);
              patchJump(brDelNeg, curPc());
              emit(OP_MOV, delReg, zero, 0, 0, sp);
              size_t brD2 = emit(OP_BR, 0, 0, 0, 0, sp);
              uint32_t clampMaxPc = curPc();
              if (brDelUndef != SIZE_MAX) patchJump(brDelUndef, clampMaxPc);
              patchJump(brDelGt, clampMaxPc);
              emit(OP_MOV, delReg, maxDel, 0, 0, sp);
              uint32_t delDone = curPc();
              patchJump(brD1, delDone);
              patchJump(brD2, delDone);
            }
          }
          // Collect items to insert from args[2..]
          emit(OP_ARRAY_NEW, ins, 0, 0, 0, sp);
          for (size_t ai = 2; ai < e->args.size(); ++ai) {
            const auto &a = e->args[ai];
            if (a && a->kind == "spread") {
              uint16_t src = compileExpr(a->left.get());
              emitArrayCopyInto(ins, src, sp);
            } else {
              uint16_t val = compileExpr(a.get());
              emitArrayPushVal(0xFFFF, ins, val, sp);
            }
          }
          emit(OP_ARRAY_LEN, insLen, ins, 0, 0, sp);
          // 1. Copy deleted elements into `dst`
          emit(OP_MOV, idx, zero, 0, 0, sp);
          uint32_t delHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, delReg, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brDelCopyDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ADD_I32, tmpIdx, startReg, idx, 0, sp);
          emit(OP_ARRAY_GET, elem, arr, tmpIdx, 0, sp);
          emitArrayPushVal(0xFFFF, dst, elem, sp);
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(delHdr), sp);
          patchJump(brDelCopyDone, curPc());

          // 2. Shift tail left (if shrinking) or right (if growing)
          emit(OP_ADD_I32, tailStart, startReg, delReg, 0, sp);
          emit(OP_SUB_I32, tailLen, len, tailStart, 0, sp);
          emit(OP_SUB_I32, newLen, len, delReg, 0, sp);
          emit(OP_ADD_I32, newLen, newLen, insLen, 0, sp);
          emit(OP_LT_I32, cond, insLen, delReg, 0, sp);
          size_t brShrink = emit(OP_COND_BR, 0, cond, 0, 0, sp);
          emit(OP_GT_I32, cond, insLen, delReg, 0, sp);
          size_t brGrow = emit(OP_COND_BR, 0, cond, 0, 0, sp);
          size_t brShiftDone0 = emit(OP_BR, 0, 0, 0, 0, sp);

          // Shrink: shift tail left, then resize down
          patchJump(brShrink, curPc());
          emit(OP_MOV, idx, zero, 0, 0, sp);
          uint32_t shLHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, tailLen, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brShLDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ADD_I32, tmpIdx, tailStart, idx, 0, sp);
          emit(OP_ARRAY_GET, elem, arr, tmpIdx, 0, sp);
          emit(OP_ADD_I32, dstIdx, startReg, insLen, 0, sp);
          emit(OP_ADD_I32, dstIdx, dstIdx, idx, 0, sp);
          emit(OP_ARRAY_SET, elem, arr, dstIdx, 0, sp);
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(shLHdr), sp);
          patchJump(brShLDone, curPc());
          emit(OP_ARRAY_RESIZE, 0xFFFF, arr, newLen, 0, sp);
          size_t brShiftDone1 = emit(OP_BR, 0, 0, 0, 0, sp);

          // Grow: push `insLen - delReg` undefs, then shift tail right from back to front
          patchJump(brGrow, curPc());
          emit(OP_SUB_I32, diff, insLen, delReg, 0, sp);
          emit(OP_CONST_UNDEF, uVal, 0, 0, 0, sp);
          emit(OP_MOV, idx, zero, 0, 0, sp);
          uint32_t grHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, diff, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brGrDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emitArrayPushVal(0xFFFF, arr, uVal, sp);
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(grHdr), sp);
          patchJump(brGrDone, curPc());
          emit(OP_SUB_I32, idx, tailLen, one, 0, sp);
          uint32_t shRHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_GE_I32, cond, idx, zero, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brShRDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ADD_I32, tmpIdx, tailStart, idx, 0, sp);
          emit(OP_ARRAY_GET, elem, arr, tmpIdx, 0, sp);
          emit(OP_ADD_I32, dstIdx, startReg, insLen, 0, sp);
          emit(OP_ADD_I32, dstIdx, dstIdx, idx, 0, sp);
          emit(OP_ARRAY_SET, elem, arr, dstIdx, 0, sp);
          emit(OP_SUB_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(shRHdr), sp);
          uint32_t shiftEndPc = curPc();
          patchJump(brShRDone, shiftEndPc);
          patchJump(brShiftDone0, shiftEndPc);
          patchJump(brShiftDone1, shiftEndPc);

          // 3. Write inserted items into arr[startReg .. startReg + insLen - 1]
          emit(OP_MOV, idx, zero, 0, 0, sp);
          uint32_t insHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, insLen, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brInsDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, elem, ins, idx, 0, sp);
          emit(OP_ADD_I32, dstIdx, startReg, idx, 0, sp);
          emit(OP_ARRAY_SET, elem, arr, dstIdx, 0, sp);
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(insHdr), sp);
          patchJump(brInsDone, curPc());
          nextReg = mark;
        } else if (e->op == "sort") {
          const HirExpr *cbExpr = (e->args.size() > 0 && e->args[0] && e->args[0]->kind != "undef")
                                      ? e->args[0].get()
                                      : nullptr;
          uint16_t cbReg = cbExpr ? compileExpr(cbExpr) : 0xFFFF;
          uint16_t cbArity = cbExpr ? resolveCallbackArity(cbExpr, mc.prog, 2, 2) : 0;
          uint16_t mark = nextReg;
          uint16_t len = allocReg(), zero = allocReg(), one = allocReg(), two = allocReg();
          uint16_t tmp = allocReg(), uVal = allocReg(), width = allocReg(), left = allocReg();
          uint16_t mid = allocReg(), right = allocReg(), iReg = allocReg(), jReg = allocReg(), kReg = allocReg();
          uint16_t aVal = allocReg(), bVal = allocReg(), cond = allocReg(), notCond = allocReg();
          uint16_t takeRight = allocReg(), zeroF64 = allocReg(), cmpVal = allocReg();
          emit(OP_MOV, dst, arr, 0, 0, sp);
          emit(OP_ARRAY_LEN, len, arr, 0, 0, sp);
          emit(OP_CONST_I32, zero, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          emit(OP_CONST_I32, two, 0, 0, 2, sp);
          emit(OP_CONST_UNDEF, uVal, 0, 0, 0, sp);
          emit(OP_CONST_F64, zeroF64, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
          emit(OP_LE_I32, cond, len, one, 0, sp);
          size_t brTrivial = emit(OP_COND_BR, 0, cond, 0, 0, sp);

          // Allocate temp merge buffer `tmp` of length `len`
          emit(OP_ARRAY_NEW, tmp, 0, 0, 0, sp);
          emit(OP_MOV, kReg, zero, 0, 0, sp);
          uint32_t allocHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, kReg, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brAllocDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emitArrayPushVal(0xFFFF, tmp, uVal, sp);
          emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(allocHdr), sp);
          patchJump(brAllocDone, curPc());

          // Bottom-up stable merge sort: width = 1, 2, 4, ...
          emit(OP_MOV, width, one, 0, 0, sp);
          uint32_t widthHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, width, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brWidthDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);

          emit(OP_MOV, left, zero, 0, 0, sp);
          uint32_t leftHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, left, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brLeftDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);

          // mid = min(left + width, len), right = min(mid + width, len)
          emit(OP_ADD_I32, mid, left, width, 0, sp);
          emit(OP_GT_I32, cond, mid, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brMidOk = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_MOV, mid, len, 0, 0, sp);
          patchJump(brMidOk, curPc());

          emit(OP_ADD_I32, right, mid, width, 0, sp);
          emit(OP_GT_I32, cond, right, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brRightOk = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_MOV, right, len, 0, 0, sp);
          patchJump(brRightOk, curPc());

          emit(OP_MOV, iReg, left, 0, 0, sp);
          emit(OP_MOV, jReg, mid, 0, 0, sp);
          emit(OP_MOV, kReg, left, 0, 0, sp);

          // Merge arr[left..mid) and arr[mid..right) into tmp[left..right)
          uint32_t mrgHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, iReg, mid, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brMrgEnd1 = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_LT_I32, cond, jReg, right, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brMrgEnd2 = emit(OP_COND_BR, 0, notCond, 0, 0, sp);

          emit(OP_ARRAY_GET, aVal, arr, iReg, 0, sp);
          emit(OP_ARRAY_GET, bVal, arr, jReg, 0, sp);
          // Compare aVal vs bVal -> set takeRight (true iff aVal > bVal; false on <= or NaN for stability!)
          if (cbReg != 0xFFFF) {
            size_t brCbUndef = SIZE_MAX;
            if (mayBeUndefinedType(cbExpr->type)) {
              uint16_t isU = allocReg();
              emit(OP_STRICT_EQ, isU, cbReg, uVal, 0, sp);
              brCbUndef = emit(OP_COND_BR, 0, isU, 0, 0, sp);
            }
            emitInvokeCallbackReg(cmpVal, cbReg, cbArity, {aVal, bVal}, sp);
            emit(OP_LT_F64, takeRight, zeroF64, cmpVal, 0, sp);
            if (brCbUndef != SIZE_MAX) {
              size_t brCmpDone = emit(OP_BR, 0, 0, 0, 0, sp);
              patchJump(brCbUndef, curPc());
              // Default string comparison fallback when runtime compareFn === undefined
              uint16_t sa = allocReg(), sb = allocReg(), la = allocReg(), lb = allocReg(), mlen = allocReg();
              uint16_t ci = allocReg(), ca = allocReg(), cb2 = allocReg();
              emit(OP_CONST_BOOL, takeRight, 0, 0, 0, sp);
              emit(OP_STRICT_EQ, cond, bVal, uVal, 0, sp);
              size_t brBU = emit(OP_COND_BR, 0, cond, 0, 0, sp);
              emit(OP_STRICT_EQ, cond, aVal, uVal, 0, sp);
              size_t brAU = emit(OP_COND_BR, 0, cond, 0, 0, sp);
              if (mc.isV3) {
                emit(OP_STR_TO_STRING, sa, aVal, 0, 0, sp);
                emit(OP_STR_TO_STRING, sb, bVal, 0, 0, sp);
              } else {
                emit(OP_MOV, sa, aVal, 0, 0, sp);
                emit(OP_MOV, sb, bVal, 0, 0, sp);
              }
              emit(OP_STR_LEN, la, sa, 0, 0, sp);
              emit(OP_STR_LEN, lb, sb, 0, 0, sp);
              emit(OP_LT_I32, cond, la, lb, 0, sp);
              size_t brLaLt = emit(OP_COND_BR, 0, cond, 0, 0, sp);
              emit(OP_MOV, mlen, lb, 0, 0, sp);
              size_t brMl = emit(OP_BR, 0, 0, 0, 0, sp);
              patchJump(brLaLt, curPc());
              emit(OP_MOV, mlen, la, 0, 0, sp);
              patchJump(brMl, curPc());
              emit(OP_MOV, ci, zero, 0, 0, sp);
              uint32_t scHdr = curPc();
              emit(OP_FUEL, 0, 2, 0, 0, sp);
              emit(OP_LT_I32, cond, ci, mlen, 0, sp);
              emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
              size_t brScLen = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
              emit(OP_STR_CHAR_CODE_AT, ca, sa, ci, 0, sp);
              emit(OP_STR_CHAR_CODE_AT, cb2, sb, ci, 0, sp);
              emit(OP_GT_I32, cond, ca, cb2, 0, sp);
              size_t brGtCh = emit(OP_COND_BR, 0, cond, 0, 0, sp);
              emit(OP_LT_I32, cond, ca, cb2, 0, sp);
              size_t brLtCh = emit(OP_COND_BR, 0, cond, 0, 0, sp);
              emit(OP_ADD_I32, ci, ci, one, 0, sp);
              emit(OP_BR, 0, 0, 0, static_cast<int32_t>(scHdr), sp);
              patchJump(brScLen, curPc());
              emit(OP_GT_I32, takeRight, la, lb, 0, sp);
              size_t brScDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
              uint32_t setTruePc = curPc();
              patchJump(brAU, setTruePc);
              patchJump(brGtCh, setTruePc);
              emit(OP_CONST_BOOL, takeRight, 0, 0, 1, sp);
              uint32_t scEndPc = curPc();
              patchJump(brBU, scEndPc);
              patchJump(brLtCh, scEndPc);
              patchJump(brScDone1, scEndPc);
              patchJump(brCmpDone, scEndPc);
            }
          } else {
            // Default JS lexicographic UTF-16 string sort (undefined sorts to end)
            uint16_t sa = allocReg(), sb = allocReg(), la = allocReg(), lb = allocReg(), mlen = allocReg();
            uint16_t ci = allocReg(), ca = allocReg(), cb2 = allocReg();
            emit(OP_CONST_BOOL, takeRight, 0, 0, 0, sp);
            emit(OP_STRICT_EQ, cond, bVal, uVal, 0, sp);
            size_t brBU = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            emit(OP_STRICT_EQ, cond, aVal, uVal, 0, sp);
            size_t brAU = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            if (mc.isV3) {
              emit(OP_STR_TO_STRING, sa, aVal, 0, 0, sp);
              emit(OP_STR_TO_STRING, sb, bVal, 0, 0, sp);
            } else {
              emit(OP_MOV, sa, aVal, 0, 0, sp);
              emit(OP_MOV, sb, bVal, 0, 0, sp);
            }
            emit(OP_STR_LEN, la, sa, 0, 0, sp);
            emit(OP_STR_LEN, lb, sb, 0, 0, sp);
            emit(OP_LT_I32, cond, la, lb, 0, sp);
            size_t brLaLt = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            emit(OP_MOV, mlen, lb, 0, 0, sp);
            size_t brMl = emit(OP_BR, 0, 0, 0, 0, sp);
            patchJump(brLaLt, curPc());
            emit(OP_MOV, mlen, la, 0, 0, sp);
            patchJump(brMl, curPc());
            emit(OP_MOV, ci, zero, 0, 0, sp);
            uint32_t scHdr = curPc();
            emit(OP_FUEL, 0, 2, 0, 0, sp);
            emit(OP_LT_I32, cond, ci, mlen, 0, sp);
            emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
            size_t brScLen = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
            emit(OP_STR_CHAR_CODE_AT, ca, sa, ci, 0, sp);
            emit(OP_STR_CHAR_CODE_AT, cb2, sb, ci, 0, sp);
            emit(OP_GT_I32, cond, ca, cb2, 0, sp);
            size_t brGtCh = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            emit(OP_LT_I32, cond, ca, cb2, 0, sp);
            size_t brLtCh = emit(OP_COND_BR, 0, cond, 0, 0, sp);
            emit(OP_ADD_I32, ci, ci, one, 0, sp);
            emit(OP_BR, 0, 0, 0, static_cast<int32_t>(scHdr), sp);
            patchJump(brScLen, curPc());
            emit(OP_GT_I32, takeRight, la, lb, 0, sp);
            size_t brScDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
            uint32_t setTruePc = curPc();
            patchJump(brAU, setTruePc);
            patchJump(brGtCh, setTruePc);
            emit(OP_CONST_BOOL, takeRight, 0, 0, 1, sp);
            uint32_t scEndPc = curPc();
            patchJump(brBU, scEndPc);
            patchJump(brLtCh, scEndPc);
            patchJump(brScDone1, scEndPc);
          }

          size_t brTakeR = emit(OP_COND_BR, 0, takeRight, 0, 0, sp);
          emit(OP_ARRAY_SET, aVal, tmp, kReg, 0, sp);
          emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
          size_t brPicked = emit(OP_BR, 0, 0, 0, 0, sp);
          patchJump(brTakeR, curPc());
          emit(OP_ARRAY_SET, bVal, tmp, kReg, 0, sp);
          emit(OP_ADD_I32, jReg, jReg, one, 0, sp);
          patchJump(brPicked, curPc());
          emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(mrgHdr), sp);

          uint32_t drainLPc = curPc();
          patchJump(brMrgEnd1, drainLPc);
          patchJump(brMrgEnd2, drainLPc);
          // Drain remaining left
          uint32_t drLHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, iReg, mid, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brDrLDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, aVal, arr, iReg, 0, sp);
          emit(OP_ARRAY_SET, aVal, tmp, kReg, 0, sp);
          emit(OP_ADD_I32, iReg, iReg, one, 0, sp);
          emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(drLHdr), sp);
          patchJump(brDrLDone, curPc());
          // Drain remaining right
          uint32_t drRHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, jReg, right, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brDrRDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, bVal, arr, jReg, 0, sp);
          emit(OP_ARRAY_SET, bVal, tmp, kReg, 0, sp);
          emit(OP_ADD_I32, jReg, jReg, one, 0, sp);
          emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(drRHdr), sp);
          patchJump(brDrRDone, curPc());
          // Copy tmp[left..right) back into arr[left..right)
          emit(OP_MOV, kReg, left, 0, 0, sp);
          uint32_t cpHdr = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, kReg, right, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brCpDone = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, aVal, tmp, kReg, 0, sp);
          emit(OP_ARRAY_SET, aVal, arr, kReg, 0, sp);
          emit(OP_ADD_I32, kReg, kReg, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(cpHdr), sp);
          patchJump(brCpDone, curPc());

          emit(OP_MOV, left, right, 0, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(leftHdr), sp);
          patchJump(brLeftDone, curPc());

          emit(OP_MUL_I32, width, width, two, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(widthHdr), sp);
          uint32_t sortEndPc = curPc();
          patchJump(brWidthDone, sortEndPc);
          patchJump(brTrivial, sortEndPc);
          nextReg = mark;
        } else {
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        }
        if (e->optional) finishOptNullCheck(dst, optBrs, sp);
        return dst;
      }
      if (e->kind == "map_op") {
        if (!mc.isV3) {
          error = "r05-bytecode-v2-unsupported: map_op requires bytecode v3";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        if (e->op == "new") {
          emit(OP_MAP_NEW, dst, 0, 0, 0, sp);
          return dst;
        }
        if (!e->receiver) {
          error = "r05-bytecode-invalid-map-op: map_op '" + e->op + "' requires receiver";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        const bool isRecvOnly = (e->op == "size" || e->op == "clear" || e->op == "keys" || e->op == "values" || e->op == "entries");
        const bool isArg1Op = (e->op == "get" || e->op == "has" || e->op == "delete");
        const bool isSetOp = (e->op == "set");
        if (!isRecvOnly && !isArg1Op && !isSetOp) {
          error = "r05-bytecode-invalid-map-op: unsupported map_op '" + e->op + "'";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        if (isArg1Op && (e->args.size() < 1 || !e->args[0])) {
          error = "r05-bytecode-invalid-map-op: map_op '" + e->op + "' requires 1 argument";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        if (isSetOp && (e->args.size() < 2 || !e->args[0] || !e->args[1])) {
          error = "r05-bytecode-invalid-map-op: map_op 'set' requires 2 arguments";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        uint16_t recv = compileExpr(e->receiver.get());
        std::pair<size_t, size_t> optBrs{0, 0};
        if (e->optional) optBrs = emitOptNullCheck(recv, sp);
        if (e->op == "size") {
          emit(OP_MAP_SIZE, dst, recv, 0, 0, sp);
          if (stripNullish(e->type) == "i32") emit(OP_CONV_SCALAR, dst, dst, 0, 12, sp);
        } else if (e->op == "clear") {
          emit(OP_MAP_SIZE, dst, recv, 0, 1, sp);
        } else if (e->op == "entries") {
          emit(OP_COLLECTION_ENTRIES, dst, recv, 0, 0, sp);
        } else if (e->op == "keys" || e->op == "values") {
          uint16_t mark = nextReg;
          uint16_t snap = allocReg(), len = allocReg(), idx = allocReg(), one = allocReg();
          uint16_t slotIdx = allocReg(), cond = allocReg(), notCond = allocReg();
          uint16_t pair = allocReg(), elem = allocReg();
          emit(OP_COLLECTION_ENTRIES, snap, recv, 0, 0, sp);
          emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
          emit(OP_ARRAY_LEN, len, snap, 0, 0, sp);
          emit(OP_CONST_I32, idx, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          emit(OP_CONST_I32, slotIdx, 0, 0, e->op == "keys" ? 0 : 1, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, pair, snap, idx, 0, sp);
          emit(OP_ARRAY_GET, elem, pair, slotIdx, 0, sp);
          emitArrayPushVal(0xFFFF, dst, elem, sp);
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brExit, curPc());
          nextReg = mark;
        } else if (isArg1Op) {
          uint8_t op = (e->op == "get") ? OP_MAP_GET : (e->op == "has" ? OP_MAP_HAS : OP_MAP_DELETE);
          emit(op, dst, recv, compileExpr(e->args[0].get()), 0, sp);
        } else {
          uint16_t k = compileExpr(e->args[0].get());
          uint16_t v = compileExpr(e->args[1].get());
          emit(OP_MAP_SET, v, recv, k, 0, sp);
          emit(OP_MOV, dst, recv, 0, 0, sp);
        }
        if (e->optional) finishOptNullCheck(dst, optBrs, sp);
        return dst;
      }
      if (e->kind == "set_op") {
        if (!mc.isV3) {
          error = "r05-bytecode-v2-unsupported: set_op requires bytecode v3";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        if (e->op == "new") {
          emit(OP_SET_NEW, dst, 0, 0, 0, sp);
          return dst;
        }
        if (!e->receiver) {
          error = "r05-bytecode-invalid-set-op: set_op '" + e->op + "' requires receiver";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        const bool isRecvOnly = (e->op == "size" || e->op == "clear" || e->op == "keys" || e->op == "values" || e->op == "entries");
        const bool isArg1Op = (e->op == "add" || e->op == "has" || e->op == "delete");
        if (!isRecvOnly && !isArg1Op) {
          error = "r05-bytecode-invalid-set-op: unsupported set_op '" + e->op + "'";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        if (isArg1Op && (e->args.size() < 1 || !e->args[0])) {
          error = "r05-bytecode-invalid-set-op: set_op '" + e->op + "' requires 1 argument";
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        uint16_t recv = compileExpr(e->receiver.get());
        std::pair<size_t, size_t> optBrs{0, 0};
        if (e->optional) optBrs = emitOptNullCheck(recv, sp);
        if (e->op == "size") {
          emit(OP_SET_SIZE, dst, recv, 0, 0, sp);
          if (stripNullish(e->type) == "i32") emit(OP_CONV_SCALAR, dst, dst, 0, 12, sp);
        } else if (e->op == "clear") {
          emit(OP_SET_SIZE, dst, recv, 0, 1, sp);
        } else if (e->op == "keys" || e->op == "values") {
          emit(OP_COLLECTION_ENTRIES, dst, recv, 0, 1, sp);
        } else if (e->op == "entries") {
          uint16_t mark = nextReg;
          uint16_t snap = allocReg(), len = allocReg(), idx = allocReg(), one = allocReg();
          uint16_t cond = allocReg(), notCond = allocReg(), elem = allocReg(), pair = allocReg();
          emit(OP_COLLECTION_ENTRIES, snap, recv, 0, 1, sp);
          emit(OP_ARRAY_NEW, dst, 0, 0, 0, sp);
          emit(OP_ARRAY_LEN, len, snap, 0, 0, sp);
          emit(OP_CONST_I32, idx, 0, 0, 0, sp);
          emit(OP_CONST_I32, one, 0, 0, 1, sp);
          uint32_t hdrPc = curPc();
          emit(OP_FUEL, 0, 2, 0, 0, sp);
          emit(OP_LT_I32, cond, idx, len, 0, sp);
          emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
          size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
          emit(OP_ARRAY_GET, elem, snap, idx, 0, sp);
          uint16_t pBase = allocContig(2);
          emit(OP_MOV, pBase, elem, 0, 0, sp);
          emit(OP_MOV, pBase + 1, elem, 0, 0, sp);
          emit(OP_ARRAY_NEW, pair, pBase, 2, 0, sp);
          emitArrayPushVal(0xFFFF, dst, pair, sp);
          emit(OP_ADD_I32, idx, idx, one, 0, sp);
          emit(OP_BR, 0, 0, 0, static_cast<int32_t>(hdrPc), sp);
          patchJump(brExit, curPc());
          nextReg = mark;
        } else if (e->op == "add") {
          uint16_t v = compileExpr(e->args[0].get());
          emit(OP_SET_ADD, 0, recv, v, 0, sp);
          emit(OP_MOV, dst, recv, 0, 0, sp);
        } else {
          uint8_t op = (e->op == "has") ? OP_SET_HAS : OP_SET_DELETE;
          emit(op, dst, recv, compileExpr(e->args[0].get()), 0, sp);
        }
        if (e->optional) finishOptNullCheck(dst, optBrs, sp);
        return dst;
      }
      if (e->kind == "math_op") {
        if (mc.isV3) {
          int uid = mathUnaryId(e->op);
          if (uid >= 0 && !e->args.empty()) {
            emit(OP_MATH_UNARY, dst, compileExpr(e->args[0].get()), 0, uid, sp);
            return dst;
          }
          int bid = mathBinaryId(e->op);
          if (bid >= 0 && e->args.size() >= 2) {
            emit(OP_MATH_BINARY, dst, compileExpr(e->args[0].get()), compileExpr(e->args[1].get()), bid, sp);
            return dst;
          }
        }
        if (e->op == "imul" && e->args.size() >= 2) {
          emit(OP_MUL_I32, dst, compileExpr(e->args[0].get()), compileExpr(e->args[1].get()), 0, sp);
        } else if (e->op == "fround" && !e->args.empty()) {
          emit(OP_F32_ROUND, dst, compileExpr(e->args[0].get()), 0, 0, sp);
        } else if (e->op == "sign" && !e->args.empty()) {
          uint16_t x = compileExpr(e->args[0].get());
          uint16_t z = allocReg(), cmp = allocReg();
          emit(OP_CONST_F64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
          emit(OP_LT_F64, cmp, z, x, 0, sp);
          size_t brPos = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_LT_F64, cmp, x, z, 0, sp);
          size_t brNeg = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
          emit(OP_MOV, dst, x, 0, 0, sp);
          size_t brDone1 = emit(OP_BR, 0, 0, 0, 0, sp);
          patchJump(brPos, curPc());
          emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(mc.internF64(0x3ff0000000000000ULL)), sp);
          size_t brDone2 = emit(OP_BR, 0, 0, 0, 0, sp);
          patchJump(brNeg, curPc());
          emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(mc.internF64(0xbff0000000000000ULL)), sp);
          uint32_t endPc = curPc();
          patchJump(brDone1, endPc);
          patchJump(brDone2, endPc);
        } else if (e->op == "abs" && !e->args.empty()) {
          uint16_t x = compileExpr(e->args[0].get());
          uint16_t z = allocReg(), isNeg = allocReg();
          emit(OP_CONST_F64, z, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
          emit(OP_LT_F64, isNeg, x, z, 0, sp);
          size_t brNeg = emit(OP_COND_BR, 0, isNeg, 0, 0, sp);
          emit(OP_MOV, dst, x, 0, 0, sp);
          size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
          patchJump(brNeg, curPc());
          emit(OP_NEG_F64, dst, x, 0, 0, sp);
          patchJump(brDone, curPc());
        } else {
          emit(OP_CONST_F64, dst, 0, 0, static_cast<int32_t>(mc.internF64(0ULL)), sp);
        }
        return dst;
      }
      if (e->kind == "typeof") {
        uint16_t v = compileExpr(e->left.get());
        if (mc.isV3) {
          emit(OP_TYPEOF_OP, dst, v, 0, 0, sp);
        } else {
          llvm::StringRef t = e->left ? llvm::StringRef(e->left->type) : llvm::StringRef("");
          if (t.empty() || t == "unknown" || t == "any" || isUnionType(t)) {
            uint16_t tmp = allocReg(), cmp = allocReg(), probe = allocReg();
            std::vector<size_t> doneJumps;
            // 1. undefined?
            emit(OP_CONST_UNDEF, tmp, 0, 0, 0, sp);
            emit(OP_STRICT_EQ, cmp, v, tmp, 0, sp);
            size_t brUndef = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
            // 2. null? -> "object"
            emit(OP_CONST_NULL, tmp, 0, 0, 0, sp);
            emit(OP_STRICT_EQ, cmp, v, tmp, 0, sp);
            size_t brNull = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
            // 3. boolean?
            emit(OP_CONST_BOOL, tmp, 0, 0, 1, sp);
            emit(OP_STRICT_EQ, cmp, v, tmp, 0, sp);
            size_t brBoolT = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
            emit(OP_CONST_BOOL, tmp, 0, 0, 0, sp);
            emit(OP_STRICT_EQ, cmp, v, tmp, 0, sp);
            size_t brBoolF = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
            // 4. number? (add_dyn(v, 0) === v || v !== v)
            emit(OP_CONST_I32, tmp, 0, 0, 0, sp);
            emit(OP_ADD_DYN, probe, v, tmp, 0, sp);
            emit(OP_STRICT_EQ, cmp, probe, v, 0, sp);
            size_t brNum1 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
            emit(OP_STRICT_EQ, cmp, v, v, 1, sp); // v !== v (NaN)
            size_t brNum2 = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
            // 5. string? (add_dyn(v, "") === v)
            emit(OP_CONST_STR, tmp, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
            emit(OP_ADD_DYN, probe, v, tmp, 0, sp);
            emit(OP_STRICT_EQ, cmp, probe, v, 0, sp);
            size_t brStr = emit(OP_COND_BR, 0, cmp, 0, 0, sp);
            // Default: "object"
            patchJump(brNull, curPc());
            emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("object")), sp);
            doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
            patchJump(brUndef, curPc());
            emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("undefined")), sp);
            doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
            patchJump(brBoolT, curPc());
            patchJump(brBoolF, curPc());
            emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("boolean")), sp);
            doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
            patchJump(brNum1, curPc());
            patchJump(brNum2, curPc());
            emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("number")), sp);
            doneJumps.push_back(emit(OP_BR, 0, 0, 0, 0, sp));
            patchJump(brStr, curPc());
            emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8("string")), sp);
            uint32_t endPc = curPc();
            for (size_t j : doneJumps) patchJump(j, endPc);
            return dst;
          }
          llvm::StringRef res = "object";
          if (isNumericType(t)) res = "number";
          else if (t == "bool" || t == "boolean") res = "boolean";
          else if (t == "string") res = "string";
          else if (t == "undefined" || t == "void") res = "undefined";
          else if (isFunctionType(t)) res = "function";
          emit(OP_CONST_STR, dst, 0, 0, static_cast<int32_t>(mc.internStrUtf8(res)), sp);
        }
        return dst;
      }
      if (e->kind == "instanceof") {
        uint16_t obj = compileExpr(e->left.get());
        if (e->target == "builtin:Map" || e->target == "builtin:Set") {
          int32_t sentinel = (e->target == "builtin:Map") ? -1 : -2;
          if (mc.isV3) {
            emit(OP_INSTANCEOF_OP, dst, obj, 0, sentinel, sp);
          } else {
            emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
          }
          return dst;
        }
        std::vector<const HirTypeDecl *> desc;
        mc.collectAllDescendants(e->target, desc);
        if (desc.empty()) {
          emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
          return dst;
        }
        if (desc.size() == 1) {
          int32_t targetTid = desc[0]->numericTypeId;
          if (mc.isV3) {
            emit(OP_INSTANCEOF_OP, dst, obj, 0, targetTid, sp);
          } else {
            uint16_t tid = allocReg(), exp = allocReg();
            emit(OP_GET_TYPE_ID, tid, obj, 0, 0, sp);
            emit(OP_CONST_I32, exp, 0, 0, targetTid, sp);
            emit(OP_STRICT_EQ, dst, tid, exp, 0, sp);
          }
          return dst;
        }
        emit(OP_CONST_BOOL, dst, 0, 0, 0, sp);
        std::vector<size_t> hitJumps;
        uint16_t matchedReg = allocReg();
        uint16_t objTidReg = mc.isV3 ? 0 : allocReg();
        uint16_t expTidReg = mc.isV3 ? 0 : allocReg();
        if (!mc.isV3) {
          emit(OP_GET_TYPE_ID, objTidReg, obj, 0, 0, sp);
        }
        for (const auto *d : desc) {
          if (mc.isV3) {
            emit(OP_INSTANCEOF_OP, matchedReg, obj, 0, d->numericTypeId, sp);
          } else {
            emit(OP_CONST_I32, expTidReg, 0, 0, d->numericTypeId, sp);
            emit(OP_STRICT_EQ, matchedReg, objTidReg, expTidReg, 0, sp);
          }
          hitJumps.push_back(emit(OP_COND_BR, 0, matchedReg, 0, 0, sp));
        }
        size_t brDone = emit(OP_BR, 0, 0, 0, 0, sp);
        uint32_t hitPc = curPc();
        for (size_t j : hitJumps) patchJump(j, hitPc);
        emit(OP_CONST_BOOL, dst, 0, 0, 1, sp);
        patchJump(brDone, curPc());
        return dst;
      }
      if (e->kind == "seq") {
        if (e->op.rfind("console.", 0) == 0) {
          int32_t level = (e->op == "console.warn") ? 1
                          : (e->op == "console.error" || e->op == "console.assert") ? 2 : 0;
          uint16_t mark = nextReg;
          if (e->op == "console.assert") {
            size_t argStart = 0;
            size_t brPass = SIZE_MAX;
            if (!e->args.empty()) {
              uint16_t condVal = compileExpr(e->args[0].get());
              brPass = emit(OP_COND_BR, 0, condVal, 0, 0, sp);
              argStart = 1;
            }
            uint16_t msg = allocReg();
            if (argStart >= e->args.size()) {
              emit(OP_CONST_STR, msg, 0, 0, static_cast<int32_t>(mc.internStrUtf8("Assertion failed")), sp);
            } else {
              emit(OP_CONST_STR, msg, 0, 0, static_cast<int32_t>(mc.internStrUtf8("Assertion failed:")), sp);
              uint16_t spStr = allocReg();
              emit(OP_CONST_STR, spStr, 0, 0, static_cast<int32_t>(mc.internStrUtf8(" ")), sp);
              for (size_t i = argStart; i < e->args.size(); ++i) {
                uint16_t av = compileExpr(e->args[i].get());
                uint16_t as = allocReg();
                if (mc.isV3) emit(OP_STR_TO_STRING, as, av, 0, 0, sp);
                else emit(OP_MOV, as, av, 0, 0, sp);
                emit(OP_STR_CONCAT, msg, msg, spStr, 0, sp);
                emit(OP_STR_CONCAT, msg, msg, as, 0, sp);
              }
            }
            emit(OP_CONSOLE_LOG, 0, msg, 0, level, sp);
            if (brPass != SIZE_MAX) patchJump(brPass, curPc());
          } else {
            uint16_t msg = allocReg();
            if (e->args.empty()) {
              emit(OP_CONST_STR, msg, 0, 0, static_cast<int32_t>(mc.internStrUtf8("")), sp);
            } else {
              uint16_t spStr = allocReg();
              if (e->args.size() > 1) {
                emit(OP_CONST_STR, spStr, 0, 0, static_cast<int32_t>(mc.internStrUtf8(" ")), sp);
              }
              for (size_t i = 0; i < e->args.size(); ++i) {
                uint16_t av = compileExpr(e->args[i].get());
                uint16_t as = allocReg();
                if (mc.isV3) emit(OP_STR_TO_STRING, as, av, 0, 0, sp);
                else emit(OP_MOV, as, av, 0, 0, sp);
                if (i == 0) {
                  emit(OP_MOV, msg, as, 0, 0, sp);
                } else {
                  emit(OP_STR_CONCAT, msg, msg, spStr, 0, sp);
                  emit(OP_STR_CONCAT, msg, msg, as, 0, sp);
                }
              }
            }
            emit(OP_CONSOLE_LOG, 0, msg, 0, level, sp);
          }
          nextReg = mark;
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
          return dst;
        }
        if (e->args.empty()) {
          emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
        } else {
          for (size_t i = 0; i < e->args.size(); ++i) {
            compileExpr(e->args[i].get(), (i + 1 == e->args.size()) ? dst : 0xFFFF);
          }
        }
        return dst;
      }
      if (e->kind == "spread") {
        return compileExpr(e->left.get(), dst);
      }
      if (e->kind == "gpu_builtin") {
        emit(OP_CONST_U32, dst, 0, 0, 0, sp);
        return dst;
      }
      error = "r05-bytecode-unsupported-expr: unknown HIR expr kind '" + e->kind + "'";
      emit(OP_CONST_UNDEF, dst, 0, 0, 0, sp);
      return dst;
    }

    void emitStoreToLValue(const HirExpr *lhs, uint16_t valReg, const HirSpan &sp) {
      if (!lhs) return;
      if (lhs->kind == "local") {
        uint16_t r = lookupLocal(lhs->name);
        if (r != 0xFFFF && r != valReg) emit(OP_MOV, r, valReg, 0, 0, sp);
      } else if (lhs->kind == "env_var") {
        emitEnvWrite(valReg, lhs->envDepth, lhs->envSlot, sp);
      } else if (lhs->kind == "global") {
        uint32_t slot = 0;
        if (const auto *g = mc.prog.findGlobal(lhs->target)) slot = static_cast<uint32_t>(g->slotIndex);
        else {
          auto it = mc.staticFieldGlobalSlot.find(lhs->target);
          if (it != mc.staticFieldGlobalSlot.end()) slot = it->second;
        }
        emit(OP_GLOBAL_SET, 0, valReg, 0, static_cast<int32_t>(slot), sp);
      } else if (lhs->kind == "prop_get") {
        uint16_t recv = compileExpr(lhs->receiver.get());
        emit(OP_FIELD_SET, valReg, recv, static_cast<uint16_t>(lhs->fieldIndex), static_cast<int32_t>(mc.nextCacheSlot++), sp);
      } else if (lhs->kind == "elem_get") {
        uint16_t recv = compileExpr(lhs->receiver.get());
        uint16_t idx = compileExpr(!lhs->args.empty() ? lhs->args[0].get() : lhs->right.get());
        emit(OP_ARRAY_SET, valReg, recv, idx, 0, sp);
      }
    }

    void runFinallyDownTo(size_t targetDepth, const HirSpan &sp) {
      size_t releasedDownTo = spanScopes.size();
      for (size_t i = activeFinallyStack.size(); i-- > targetDepth;) {
        const auto &af = activeFinallyStack[i];
        if (af.scopeDepthAtTry < releasedDownTo) {
          for (size_t d = releasedDownTo; d-- > af.scopeDepthAtTry;) {
            emitReleaseSpansList(spanScopes[d], sp);
          }
          releasedDownTo = af.scopeDepthAtTry;
        }
        if (af.stmts && !af.stmts->empty()) {
          auto saved = activeFinallyStack;
          activeFinallyStack.resize(i);
          pushScope();
          compileStmts(*af.stmts);
          popScope(sp);
          activeFinallyStack = std::move(saved);
        }
      }
    }

    static bool isLoopStmtKind(llvm::StringRef k) {
      return k == "while" || k == "do_while" || k == "for" || k == "for_of" || k == "ecs_for_query";
    }

    static bool wrapsLoopChain(const HirStmt &s) {
      const HirStmt *cur = &s;
      while (cur->kind == "labeled" && cur->body.size() == 1) {
        cur = &cur->body[0];
        if (isLoopStmtKind(cur->kind)) return true;
      }
      return false;
    }

    std::vector<std::string> takeLoopLabels(const std::string &ownLabel) {
      std::vector<std::string> outLabels = std::move(pendingContinueLabels);
      pendingContinueLabels.clear();
      if (!ownLabel.empty()) {
        if (std::find(outLabels.begin(), outLabels.end(), ownLabel) == outLabels.end()) {
          outLabels.push_back(ownLabel);
        }
      }
      return outLabels;
    }

    void compileStmt(const HirStmt &s) {
      const auto &sp = s.span;
      if (s.kind != "labeled" && !isLoopStmtKind(s.kind)) {
        pendingContinueLabels.clear();
      }
      if (s.kind == "var") {
        if (s.captured && s.envSlot >= 0) {
          uint16_t stmtMark = nextReg;
          size_t spanCnt = spanScopes.back().size();
          uint16_t val = allocReg();
          if (s.expr) {
            uint16_t raw = compileExpr(s.expr.get());
            emitValueCloneIfNeeded(val, raw, s.type, s.expr.get(), sp);
          } else {
            emit(OP_CONST_UNDEF, val, 0, 0, 0, sp);
          }
          emitEnvWrite(val, 0, s.envSlot, sp);
          if (spanScopes.back().size() == spanCnt) nextReg = stmtMark;
        } else {
          uint16_t r = allocReg();
          uint16_t stmtMark = nextReg;
          size_t spanCnt = spanScopes.back().size();
          if (s.expr) {
            uint16_t raw = compileExpr(s.expr.get());
            emitValueCloneIfNeeded(r, raw, s.type, s.expr.get(), sp);
          } else {
            emit(OP_CONST_UNDEF, r, 0, 0, 0, sp);
          }
          if (spanScopes.back().size() == spanCnt) nextReg = stmtMark;
          defineLocal(s.name, r, s.type);
        }
        return;
      }
      if (s.kind == "expr") {
        uint16_t stmtMark = nextReg;
        size_t spanCnt = spanScopes.back().size();
        compileExpr(s.expr.get());
        if (spanScopes.back().size() == spanCnt) nextReg = stmtMark;
        return;
      }
      if (s.kind == "return") {
        uint16_t retReg = 0xFFFF;
        if (s.expr) {
          retReg = allocReg();
          uint16_t raw = compileExpr(s.expr.get());
          emitValueCloneIfNeeded(retReg, raw, fn.returnType, s.expr.get(), sp);
        }
        runFinallyDownTo(0, sp);
        emitSpanReleases(sp);
        emit(OP_RET, 0, retReg, 0, 0, sp);
        return;
      }
      if (s.kind == "throw") {
        uint16_t v = compileExpr(s.expr.get());
        size_t targetDepth = tryScopeDepthStack.empty() ? 0 : tryScopeDepthStack.back();
        emitReleaseSpansDownTo(targetDepth, sp);
        emit(OP_THROW_EXC, 0, v, 0, 0, sp);
        return;
      }
      if (s.kind == "block" && s.label.empty()) {
        uint16_t scopeMark = nextReg;
        pushScope();
        compileStmts(s.body);
        popScope(sp);
        if (tryOwnedSpansStack.empty()) nextReg = scopeMark;
        return;
      }
      if (s.kind == "labeled" && wrapsLoopChain(s)) {
        if (!s.label.empty()) pendingContinueLabels.push_back(s.label);
        compileStmt(s.body[0]);
        pendingContinueLabels.clear();
        return;
      }
      if (s.kind == "labeled" || (s.kind == "block" && !s.label.empty())) {
        pendingContinueLabels.clear();
        std::vector<std::string> lbls;
        if (!s.label.empty()) lbls.push_back(s.label);
        loopStack.push_back({std::move(lbls), {}, {}, activeFinallyStack.size(), spanScopes.size(), false});
        pushScope();
        compileStmts(s.body);
        popScope(sp);
        uint32_t endPc = curPc();
        for (size_t bp : loopStack.back().breakPatches) patchJump(bp, endPc);
        loopStack.pop_back();
        return;
      }
      if (s.kind == "if") {
        uint16_t condMark = nextReg;
        size_t spanCnt = spanScopes.back().size();
        uint16_t c = compileExpr(s.cond.get());
        uint16_t notC = allocReg();
        emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
        size_t brElse = emit(OP_COND_BR, 0, notC, 0, 0, sp);
        if (spanScopes.back().size() == spanCnt) nextReg = condMark;
        uint16_t thenMark = nextReg;
        pushScope();
        compileStmts(s.thenStmts);
        popScope(sp);
        if (tryOwnedSpansStack.empty()) nextReg = thenMark;
        if (s.elseStmts.empty()) {
          patchJump(brElse, curPc());
        } else {
          size_t brEnd = emit(OP_BR, 0, 0, 0, 0, sp);
          patchJump(brElse, curPc());
          uint16_t elseMark = nextReg;
          pushScope();
          compileStmts(s.elseStmts);
          popScope(sp);
          if (tryOwnedSpansStack.empty()) nextReg = elseMark;
          patchJump(brEnd, curPc());
        }
        return;
      }
      if (s.kind == "while") {
        auto loopLabels = takeLoopLabels(s.label);
        loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
        uint32_t headerPc = curPc();
        emit(OP_FUEL, 0, 2, 0, 0, sp); // Mandatory loop fuel!
        uint16_t c = compileExpr(s.cond.get());
        uint16_t notC = allocReg();
        emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
        size_t brExit = emit(OP_COND_BR, 0, notC, 0, 0, sp);
        pushScope();
        if (s.freshEnv) emitCloneOwnEnv(sp);
        compileStmts(s.body);
        popScope(sp);
        for (size_t cp : loopStack.back().continuePatches) patchJump(cp, headerPc);
        emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
        uint32_t exitPc = curPc();
        patchJump(brExit, exitPc);
        for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
        loopStack.pop_back();
        return;
      }
      if (s.kind == "do_while") {
        auto loopLabels = takeLoopLabels(s.label);
        loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
        uint32_t bodyPc = curPc();
        emit(OP_FUEL, 0, 2, 0, 0, sp);
        pushScope();
        if (s.freshEnv) emitCloneOwnEnv(sp);
        compileStmts(s.body);
        popScope(sp);
        uint32_t condPc = curPc();
        for (size_t cp : loopStack.back().continuePatches) patchJump(cp, condPc);
        uint16_t c = compileExpr(s.cond.get());
        emit(OP_COND_BR, 0, c, 0, static_cast<int32_t>(bodyPc), sp);
        uint32_t exitPc = curPc();
        for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
        loopStack.pop_back();
        return;
      }
      if (s.kind == "for") {
        auto loopLabels = takeLoopLabels(s.label);
        pushScope();
        if (s.freshEnv) emitCloneOwnEnv(sp);
        if (s.init) compileStmt(*s.init);
        loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
        uint32_t headerPc = curPc();
        emit(OP_FUEL, 0, 2, 0, 0, sp);
        size_t brExit = SIZE_MAX;
        if (s.cond) {
          uint16_t c = compileExpr(s.cond.get());
          uint16_t notC = allocReg();
          emit(OP_BOOL_NOT, notC, c, 0, 0, sp);
          brExit = emit(OP_COND_BR, 0, notC, 0, 0, sp);
        }
        pushScope();
        compileStmts(s.body);
        popScope(sp);
        uint32_t updatePc = curPc();
        for (size_t cp : loopStack.back().continuePatches) patchJump(cp, updatePc);
        if (s.freshEnv) emitCloneOwnEnv(sp);
        if (s.update) compileExpr(s.update.get());
        emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
        uint32_t exitPc = curPc();
        if (brExit != SIZE_MAX) patchJump(brExit, exitPc);
        for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
        loopStack.pop_back();
        popScope(sp);
        return;
      }
      if (s.kind == "for_of") {
        auto loopLabels = takeLoopLabels(s.label);
        pushScope();
        uint16_t iter = compileExpr(s.expr.get());
        std::string iterTy = s.expr ? stripNullish(s.expr->type) : "";
        if (mc.isV3 && (isMapType(iterTy) || isSetType(iterTy))) {
          uint16_t snap = allocReg();
          emit(OP_COLLECTION_ENTRIES, snap, iter, 0, isSetType(iterTy) ? 1 : 0, sp);
          iter = snap;
        }
        uint16_t len = allocReg(), idx = allocReg(), one = allocReg();
        emit(OP_ARRAY_LEN, len, iter, 0, 0, sp);
        emit(OP_CONST_I32, idx, 0, 0, 0, sp);
        emit(OP_CONST_I32, one, 0, 0, 1, sp);
        loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
        uint32_t headerPc = curPc();
        emit(OP_FUEL, 0, 2, 0, 0, sp);
        uint16_t cond = allocReg(), notCond = allocReg();
        emit(OP_LT_I32, cond, idx, len, 0, sp);
        emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
        size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
        pushScope();
        if (s.freshEnv) emitCloneOwnEnv(sp);
        uint16_t elem = allocReg();
        emit(OP_ARRAY_GET, elem, iter, idx, 0, sp);
        if (s.captured && s.envSlot >= 0) emitEnvWrite(elem, 0, s.envSlot, sp);
        else if (!s.name.empty()) defineLocal(s.name, elem, s.type);
        else if (!s.iterVars.empty()) defineLocal(s.iterVars[0], elem, s.iterTypes.empty() ? "" : s.iterTypes[0]);
        compileStmts(s.body);
        popScope(sp);
        uint32_t stepPc = curPc();
        for (size_t cp : loopStack.back().continuePatches) patchJump(cp, stepPc);
        emit(OP_ADD_I32, idx, idx, one, 0, sp);
        emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
        uint32_t exitPc = curPc();
        patchJump(brExit, exitPc);
        for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
        loopStack.pop_back();
        popScope(sp);
        return;
      }
      if (s.kind == "ecs_for_query") {
        // Chunk iteration loop over ECS query columns!
        auto loopLabels = takeLoopLabels(s.label);
        pushScope();
        uint16_t chunkCtx = lookupLocal(fn.ecsSystem ? fn.ecsSystem->queryParam : "q");
        if (chunkCtx == 0xFFFF) chunkCtx = 0;
        uint16_t len = allocReg(), row = allocReg(), one = allocReg();
        emit(OP_ARRAY_LEN, len, chunkCtx, 0, 0, sp);
        emit(OP_CONST_I32, row, 0, 0, 0, sp);
        emit(OP_CONST_I32, one, 0, 0, 1, sp);
        loopStack.push_back({std::move(loopLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), true});
        uint32_t headerPc = curPc();
        emit(OP_FUEL, 0, 2, 0, 0, sp);
        uint16_t cond = allocReg(), notCond = allocReg();
        emit(OP_LT_I32, cond, row, len, 0, sp);
        emit(OP_BOOL_NOT, notCond, cond, 0, 0, sp);
        size_t brExit = emit(OP_COND_BR, 0, notCond, 0, 0, sp);
        auto savedEcs = ecsBindings;
        for (size_t i = 0; i < s.iterVars.size(); ++i) {
          std::string compTy = (i < s.iterTypes.size()) ? s.iterTypes[i] : "";
          ecsBindings[s.iterVars[i]] = {static_cast<uint16_t>(i), compTy, chunkCtx, row};
        }
        pushScope();
        compileStmts(s.body);
        popScope(sp);
        ecsBindings = std::move(savedEcs);
        uint32_t stepPc = curPc();
        for (size_t cp : loopStack.back().continuePatches) patchJump(cp, stepPc);
        emit(OP_ADD_I32, row, row, one, 0, sp);
        emit(OP_BR, 0, 0, 0, static_cast<int32_t>(headerPc), sp);
        uint32_t exitPc = curPc();
        patchJump(brExit, exitPc);
        for (size_t bp : loopStack.back().breakPatches) patchJump(bp, exitPc);
        loopStack.pop_back();
        popScope(sp);
        return;
      }
      if (s.kind == "switch") {
        uint16_t disc = compileExpr(s.expr.get());
        std::vector<std::string> swLabels;
        if (!s.label.empty()) swLabels.push_back(s.label);
        loopStack.push_back({std::move(swLabels), {}, {}, activeFinallyStack.size(), spanScopes.size(), false});
        std::vector<size_t> caseBr(s.cases.size(), SIZE_MAX);
        size_t defaultIdx = SIZE_MAX;
        for (size_t i = 0; i < s.cases.size(); ++i) {
          if (!s.cases[i].test) {
            defaultIdx = i;
            continue;
          }
          uint16_t tv = compileExpr(s.cases[i].test.get());
          uint16_t eq = allocReg();
          emit(OP_STRICT_EQ, eq, disc, tv, 0, s.cases[i].span);
          caseBr[i] = emit(OP_COND_BR, 0, eq, 0, 0, s.cases[i].span);
        }
        size_t brDefaultOrEnd = emit(OP_BR, 0, 0, 0, 0, sp);
        for (size_t i = 0; i < s.cases.size(); ++i) {
          uint32_t cPc = curPc();
          if (i == defaultIdx) patchJump(brDefaultOrEnd, cPc);
          else if (caseBr[i] != SIZE_MAX) patchJump(caseBr[i], cPc);
          pushScope();
          compileStmts(s.cases[i].body);
          popScope(sp);
        }
        uint32_t endPc = curPc();
        if (defaultIdx == SIZE_MAX) patchJump(brDefaultOrEnd, endPc);
        for (size_t bp : loopStack.back().breakPatches) patchJump(bp, endPc);
        loopStack.pop_back();
        return;
      }
      if (s.kind == "break" || s.kind == "continue") {
        const bool isCont = (s.kind == "continue");
        size_t idx = SIZE_MAX;
        for (size_t i = loopStack.size(); i-- > 0;) {
          if (isCont && !loopStack[i].canContinue) continue;
          if (!s.label.empty()) {
            if (loopStack[i].hasLabel(s.label)) { idx = i; break; }
          } else {
            idx = i;
            break;
          }
        }
        if (idx != SIZE_MAX) {
          runFinallyDownTo(loopStack[idx].finallyDepthAtEntry, sp);
          emitReleaseSpansDownTo(loopStack[idx].scopeDepthAtEntry, sp);
          size_t j = emit(OP_BR, 0, 0, 0, 0, sp);
          if (!isCont) loopStack[idx].breakPatches.push_back(j);
          else loopStack[idx].continuePatches.push_back(j);
        } else {
          error = "[unified-bc-cf] unresolved " + s.kind +
                  (s.label.empty() ? " target" : (" label '" + s.label + "'"));
        }
        return;
      }
      if (s.kind == "try") {
        bool hasFin = !s.finallyBody.empty();
        size_t tryScopeDepth = spanScopes.size();
        if (hasFin) activeFinallyStack.push_back({&s.finallyBody, tryScopeDepth});
        tryScopeDepthStack.push_back(tryScopeDepth);
        tryOwnedSpansStack.emplace_back();

        uint32_t tryStart = curPc();
        pushScope();
        compileStmts(s.body);
        popScope(sp);
        uint32_t tryEnd = curPc();

        std::vector<uint16_t> tryBodySpans = std::move(tryOwnedSpansStack.back());
        tryOwnedSpansStack.pop_back();
        tryScopeDepthStack.pop_back();
        if (hasFin) activeFinallyStack.pop_back();

        // Normal fallthrough from try -> run finally -> jump past handlers!
        if (hasFin) {
          pushScope();
          compileStmts(s.finallyBody);
          popScope(sp);
        }
        size_t brAfterTry = emit(OP_BR, 0, 0, 0, 0, sp);

        if (s.hasCatch) {
          uint32_t catchPc = curPc();
          if (tryEnd > tryStart) {
            out.handlers.push_back({tryStart, tryEnd, catchPc, false});
          }
          emitReleaseSpansList(tryBodySpans, sp);
          if (hasFin) activeFinallyStack.push_back({&s.finallyBody, spanScopes.size()});
          if (hasFin) tryScopeDepthStack.push_back(spanScopes.size());
          if (hasFin) tryOwnedSpansStack.emplace_back();
          uint32_t catchBodyStart = curPc();
          pushScope();
          uint16_t excReg = allocReg();
          emit(OP_CATCH_TAKE, excReg, 0, 0, 0, sp);
          if (!s.catchVar.empty()) defineLocal(s.catchVar, excReg, s.catchType);
          compileStmts(s.catchBody);
          popScope(sp);
          uint32_t catchBodyEnd = curPc();
          std::vector<uint16_t> catchBodySpans;
          if (hasFin) {
            catchBodySpans = std::move(tryOwnedSpansStack.back());
            tryOwnedSpansStack.pop_back();
            tryScopeDepthStack.pop_back();
            activeFinallyStack.pop_back();
          }

          if (hasFin) {
            pushScope();
            compileStmts(s.finallyBody);
            popScope(sp);
          }
          size_t brAfterCatch = emit(OP_BR, 0, 0, 0, 0, sp);

          if (hasFin && catchBodyEnd > catchBodyStart) {
            uint32_t finHandlerPc = curPc();
            out.handlers.push_back({catchBodyStart, catchBodyEnd, finHandlerPc, true});
            emitReleaseSpansList(catchBodySpans, sp);
            uint16_t savedExc = allocReg();
            emit(OP_CATCH_TAKE, savedExc, 0, 0, 0, sp);
            pushScope();
            compileStmts(s.finallyBody);
            popScope(sp);
            emit(OP_THROW_EXC, 0, savedExc, 0, 0, sp);
          }
          uint32_t endPc = curPc();
          patchJump(brAfterTry, endPc);
          patchJump(brAfterCatch, endPc);
        } else if (hasFin) {
          uint32_t finHandlerPc = curPc();
          if (tryEnd > tryStart) {
            out.handlers.push_back({tryStart, tryEnd, finHandlerPc, true});
          }
          emitReleaseSpansList(tryBodySpans, sp);
          uint16_t savedExc = allocReg();
          emit(OP_CATCH_TAKE, savedExc, 0, 0, 0, sp);
          pushScope();
          compileStmts(s.finallyBody);
          popScope(sp);
          emit(OP_THROW_EXC, 0, savedExc, 0, 0, sp);
          patchJump(brAfterTry, curPc());
        } else {
          patchJump(brAfterTry, curPc());
        }
        return;
      }
      error = "r05-bytecode-unsupported-stmt: unknown HIR stmt kind '" + s.kind + "'";
    }

    void compileStmts(const std::vector<HirStmt> &stmts) {
      for (const auto &s : stmts) compileStmt(s);
    }

    bool compile() {
      // 1. Assign parameter registers (`parentEnv` first if this function captures!).
      if (mc.fnExpectsEnvParam(fn)) {
        parentEnvReg = allocReg();
      }
      for (const auto &p : fn.params) {
        uint16_t r = allocReg();
        defineLocal(p.name, r, p.type);
        if (p.name == "this") thisReg = r;
      }
      out.paramCount = nextReg;

      // 2. Entry fuel MUST be at PC 0!
      emit(OP_FUEL, 0, 1, 0, 0, fn.span);

      // 3. Allocate lexical closure environment if `needsEnv`.
      if (fn.needsEnv) {
        ownEnvReg = allocReg();
        uint16_t slotCount = static_cast<uint16_t>(std::max<size_t>(fn.ownEnvSlots.size(), 1));
        if (mc.isV3) {
          emit(OP_ENV_NEW, ownEnvReg, slotCount, parentEnvReg, 0, fn.span);
        } else {
          emit(OP_NEW_OBJ, ownEnvReg, static_cast<uint16_t>(1 + slotCount), 0, 9999, fn.span);
          if (parentEnvReg != 0xFFFF) {
            emit(OP_FIELD_SET, parentEnvReg, ownEnvReg, 0, static_cast<int32_t>(mc.nextCacheSlot++), fn.span);
          }
        }
        for (const auto &p : fn.params) {
          if (p.captured && p.envSlot >= 0) {
            uint16_t pr = lookupLocal(p.name);
            emitEnvWrite(pr, 0, p.envSlot, p.span);
          }
        }
      }

      // 4. Lower function body.
      compileStmts(fn.body);

      // 5. Ensure explicit terminator (also required whenever any branch targets `curPc()`!).
      bool hasBranchToEnd = false;
      const int32_t endTarget = static_cast<int32_t>(out.ops.size());
      for (const auto &ins : out.ops) {
        if ((ins.op == OP_BR || ins.op == OP_COND_BR) && ins.imm32 == endTarget) {
          hasBranchToEnd = true;
          break;
        }
      }
      if (hasBranchToEnd || out.ops.empty() ||
          (out.ops.back().op != OP_RET && out.ops.back().op != OP_THROW_EXC &&
           out.ops.back().op != OP_UNREACHABLE_TRAP)) {
        emitSpanReleases(fn.span);
        uint16_t retReg = (fn.kind == "constructor" && thisReg != 0xFFFF) ? thisReg : 0xFFFF;
        emit(OP_RET, 0, retReg, 0, 0, fn.span);
      }

      out.regCount = std::max<uint16_t>(maxReg, 1);
      // Mark all registers up to 64 as potentially ref-traceable via runtime value tags.
      out.refRegMask = (out.regCount >= 64) ? ~0ULL : ((1ULL << out.regCount) - 1ULL);
      return error.empty();
    }
  };
};

} // namespace

bool emitUnifiedBytecode(const HirProgram &prog, const VerifiedEffects &effects,
                         const BytecodeEmitOptions &opts, BytecodeEmitResult &out,
                         std::string &errorOut) {
  (void)effects;
  ModuleCompiler mc(prog, opts);
  const uint32_t wireVer = (opts.wireVersion == 2) ? 2u : 3u;

  std::vector<RawFn> compiledFns;
  compiledFns.reserve(prog.functions.size());
  for (const auto &fn : prog.functions) {
    ModuleCompiler::FnCompiler fc(mc, fn);
    if (!fc.compile()) {
      errorOut = fc.error;
      return false;
    }
    compiledFns.push_back(std::move(fc.out));
  }

  for (const auto &rf : compiledFns) {
    if (!verifyCompiledFn(rf, wireVer, static_cast<uint32_t>(compiledFns.size()), errorOut)) {
      return false;
    }
  }

  // Compute canonical hashes
  std::array<uint8_t, 32> modId = digestOrHash32(opts.moduleIdOverride.empty() ? prog.rootFile : opts.moduleIdOverride);
  std::array<uint8_t, 32> abiH = digestOrHash32(opts.abiHashOverride.empty() ? prog.abiHash : opts.abiHashOverride);
  std::array<uint8_t, 32> schemaH =
      digestOrHash32(opts.staticSchemaHashOverride.empty() ? prog.staticSchemaHash : opts.staticSchemaHashOverride);

  // Serialize payload
  std::vector<uint8_t> payload;
  payload.reserve(4096);
  pushBytes(payload, modId.data(), 32);
  pushBytes(payload, abiH.data(), 32);
  pushBytes(payload, schemaH.data(), 32);
  pushU64(payload, opts.codeVersion);
  pushU16(payload, static_cast<uint16_t>(mc.totalGlobals));
  pushU16(payload, 0); // required_capabilities_count

  // const_pool_f64
  pushU16(payload, static_cast<uint16_t>(mc.f64Pool.size()));
  for (uint64_t bits : mc.f64Pool) pushU64(payload, bits);

  // const_pool_str (present in v2 and v3)
  pushU16(payload, static_cast<uint16_t>(mc.strPool.size()));
  for (const auto &s : mc.strPool) {
    pushU32(payload, static_cast<uint32_t>(s.size()));
    for (uint16_t cu : s) pushU16(payload, cu);
  }

  // v3 extension: type_table before functions (frozen contract §2)
  if (wireVer >= 3) {
    pushU16(payload, static_cast<uint16_t>(mc.typeTable.size()));
    for (const auto &te : mc.typeTable) {
      pushU32(payload, te.numericTypeId);
      pushU8(payload, te.kind);
      pushU16(payload, te.scalarFields);
      pushU16(payload, te.refFields);
      pushU16(payload, static_cast<uint16_t>(te.vtableFnIndices.size()));
      for (uint32_t idx : te.vtableFnIndices) pushU32(payload, idx);
    }
  }

  // functions (exact wire layout matching `runtime/tsfg-bytecode.zig:565-577`)
  pushU16(payload, static_cast<uint16_t>(compiledFns.size()));
  for (const auto &f : compiledFns) {
    pushBytes(payload, f.functionId.data(), 32);
    pushU16(payload, f.paramCount);
    pushU16(payload, f.regCount);
    pushU64(payload, f.refRegMask);
    if (wireVer >= 3) {
      pushU8(payload, f.isExported ? 1 : 0);
      pushU16(payload, static_cast<uint16_t>(f.name.size()));
      pushBytes(payload, f.name.data(), f.name.size());
      pushBytes(payload, f.sigHash.data(), 32);
      pushBytes(payload, f.effectHash.data(), 32);
      pushBytes(payload, f.captureLayoutHash.data(), 32);
    }
    pushU16(payload, static_cast<uint16_t>(f.handlers.size()));
    for (const auto &h : f.handlers) {
      pushU32(payload, h.tryStart);
      pushU32(payload, h.tryEnd);
      pushU32(payload, h.handlerPc);
      pushU8(payload, h.isFinally ? 1 : 0);
    }
    pushU32(payload, static_cast<uint32_t>(f.ops.size()));
    for (const auto &op : f.ops) {
      pushU8(payload, op.op);
      pushU8(payload, 0);
      pushU16(payload, op.dst);
      pushU16(payload, op.a);
      pushU16(payload, op.b);
      pushI32(payload, op.imm32);
      pushU32(payload, op.start);
      pushU32(payload, op.end);
    }
  }

  auto digest = sha256RawBytes(payload.data(), payload.size());
  uint32_t totalLen = static_cast<uint32_t>(48 + payload.size());

  out.bytes.clear();
  out.bytes.reserve(totalLen);
  pushBytes(out.bytes, "TSFGR05B", 8);
  pushU32(out.bytes, wireVer);
  pushU32(out.bytes, totalLen);
  pushBytes(out.bytes, digest.data(), 32);
  pushBytes(out.bytes, payload.data(), payload.size());
  out.wireVersion = wireVer;

  // Build `.tmeta` JSON sidecar
  llvm::json::Object exportsObj;
  for (const auto &[expName, targetId] : prog.exports) {
    auto fit = prog.fnIndexById.find(targetId);
    if (fit != prog.fnIndexById.end()) {
      const auto &hf = prog.functions[fit->second];
      llvm::json::Array pTypes;
      for (const auto &p : hf.params) pTypes.push_back(p.type);
      exportsObj[expName] = llvm::json::Object{
          {"fnIdx", static_cast<int64_t>(fit->second)},
          {"functionId", hf.id},
          {"name", hf.name},
          {"kind", hf.kind},
          {"paramCount", static_cast<int64_t>(hf.params.size())},
          {"paramTypes", std::move(pTypes)},
          {"returnType", hf.returnType},
          {"signatureKey", hf.signatureKey},
          {"signatureHash", hf.signatureHash},
          {"effectHash", hf.effectHash},
          {"captureLayoutHash", hf.captureLayoutHash},
      };
    }
  }

  llvm::json::Array initIndices;
  for (const auto &initId : prog.initOrder) {
    auto fit = prog.fnIndexById.find(initId);
    if (fit != prog.fnIndexById.end()) {
      const auto &cf = compiledFns[fit->second];
      bool isEmptyStub = (cf.ops.size() == 2 && cf.ops[0].op == OP_FUEL && cf.ops[1].op == OP_RET) ||
                         (cf.ops.size() == 3 && cf.ops[0].op == OP_FUEL && cf.ops[1].op == OP_CONST_UNDEF &&
                          cf.ops[2].op == OP_RET);
      if (isEmptyStub) continue;
      initIndices.push_back(static_cast<int64_t>(fit->second));
    }
  }

  llvm::json::Array fnsArr;
  for (size_t i = 0; i < prog.functions.size(); ++i) {
    const auto &hf = prog.functions[i];
    llvm::json::Array pTypes;
    for (const auto &p : hf.params) pTypes.push_back(p.type);
    llvm::json::Array effs;
    for (const auto &e : hf.effects) effs.push_back(e);
    fnsArr.push_back(llvm::json::Object{
        {"index", static_cast<int64_t>(i)},
        {"id", hf.id},
        {"name", hf.name},
        {"kind", hf.kind},
        {"exported", hf.exported},
        {"isAbi", hf.isAbi},
        {"paramCount", static_cast<int64_t>(compiledFns[i].paramCount)},
        {"paramTypes", std::move(pTypes)},
        {"returnType", hf.returnType},
        {"signatureHash", hf.signatureHash},
        {"effectHash", hf.effectHash},
        {"captureLayoutHash", hf.captureLayoutHash},
        {"effects", std::move(effs)},
    });
  }

  llvm::json::Array compArr;
  llvm::json::Array ecsArr;
  llvm::json::Array gpuArr;
  for (const auto &td : prog.types) {
    if (td.kind == "component") {
      compArr.push_back(llvm::json::Object{
          {"id", td.id},
          {"name", td.name},
          {"numericTypeId", static_cast<int64_t>(td.numericTypeId)},
          {"layoutHash", td.layoutHash},
      });
    }
  }
  for (const auto &hf : prog.functions) {
    if (hf.ecsSystem) {
      llvm::json::Array acc;
      for (const auto &a : hf.ecsSystem->accesses) {
        acc.push_back(llvm::json::Object{
            {"component", a.component},
            {"componentId", a.componentId},
            {"access", a.access},
        });
      }
      ecsArr.push_back(llvm::json::Object{
          {"name", hf.ecsSystem->name},
          {"functionId", hf.id},
          {"accesses", std::move(acc)},
      });
    }
    if (hf.gpuKernel) {
      llvm::json::Array binds;
      for (const auto &b : hf.gpuKernel->bindings) {
        binds.push_back(llvm::json::Object{
            {"name", b.name},
            {"binding", static_cast<int64_t>(b.binding)},
            {"addressSpace", b.addressSpace},
            {"elementType", b.elementType},
        });
      }
      gpuArr.push_back(llvm::json::Object{
          {"name", hf.gpuKernel->name},
          {"functionId", hf.id},
          {"workgroupSize", static_cast<int64_t>(hf.gpuKernel->workgroupSize)},
          {"bindings", std::move(binds)},
      });
    }
  }

  llvm::json::Array globalsArr;
  for (const auto &g : prog.globals) {
    globalsArr.push_back(llvm::json::Object{
        {"id", g.id},
        {"name", g.name},
        {"slot", static_cast<int64_t>(g.slotIndex)},
        {"type", g.type},
    });
  }

  out.tmetaJson = llvm::json::Object{
      {"family", "tsfg.unified-tmeta"},
      {"schemaVersion", "tsfg.hir.v1"},
      {"bytecodeVersion", static_cast<int64_t>(wireVer)},
      {"bytecodeBytes", static_cast<int64_t>(out.bytes.size())},
      {"bytecodeSha256", sha256Prefixed(llvm::StringRef(reinterpret_cast<const char *>(out.bytes.data()), out.bytes.size()))},
      {"rootFile", prog.rootFile},
      {"target", prog.target},
      {"abiHash", prog.abiHash},
      {"staticSchemaHash", prog.staticSchemaHash},
      {"codeVersion", static_cast<int64_t>(opts.codeVersion)},
      {"globalCount", static_cast<int64_t>(mc.totalGlobals)},
      {"globals", std::move(globalsArr)},
      {"initFnIndices", std::move(initIndices)},
      {"exports", std::move(exportsObj)},
      {"functions", std::move(fnsArr)},
      {"components", std::move(compArr)},
      {"ecsSystems", std::move(ecsArr)},
      {"gpuKernels", std::move(gpuArr)},
  };
  return true;
}

} // namespace tsfg::unified
