// SPDX-License-Identifier: MIT
#include "unified/binhir/binhir-decode.h"
#include <algorithm>
#include <array>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

namespace tsfg::unified::binhir {

namespace {

// Strict RFC-3629 UTF-8 validator (rejects overlong forms, surrogates, and > U+10FFFF).
bool isValidUtf8(const uint8_t *p, size_t len) {
  size_t i = 0;
  while (i < len) {
    uint8_t b0 = p[i];
    if (b0 < 0x80u) {
      i += 1;
    } else if (b0 >= 0xC2u && b0 <= 0xDFu) {
      if (len - i < 2u) return false;
      uint8_t b1 = p[i + 1];
      if ((b1 & 0xC0u) != 0x80u) return false;
      i += 2;
    } else if (b0 >= 0xE0u && b0 <= 0xEFu) {
      if (len - i < 3u) return false;
      uint8_t b1 = p[i + 1];
      uint8_t b2 = p[i + 2];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u) return false;
      if (b0 == 0xE0u && b1 < 0xA0u) return false; // overlong
      if (b0 == 0xEDu && b1 >= 0xA0u) return false; // UTF-16 surrogate U+D800..U+DFFF
      i += 3;
    } else if (b0 >= 0xF0u && b0 <= 0xF4u) {
      if (len - i < 4u) return false;
      uint8_t b1 = p[i + 1];
      uint8_t b2 = p[i + 2];
      uint8_t b3 = p[i + 3];
      if ((b1 & 0xC0u) != 0x80u || (b2 & 0xC0u) != 0x80u || (b3 & 0xC0u) != 0x80u) return false;
      if (b0 == 0xF0u && b1 < 0x90u) return false; // overlong
      if (b0 == 0xF4u && b1 > 0x8Fu) return false; // > U+10FFFF
      i += 4;
    } else {
      return false;
    }
  }
  return true;
}

uint32_t expectedRecordSize(uint32_t sectionId) {
  switch (sectionId) {
  case SECT_SPANS: return sizeof(SpanRec);
  case SECT_DIAGS: return sizeof(DiagRec);
  case SECT_TYPES: return sizeof(TypeDeclRec);
  case SECT_GLOBALS: return sizeof(GlobalRec);
  case SECT_MODULES: return sizeof(ModuleRec);
  case SECT_FUNCTIONS: return sizeof(FunctionRec);
  case SECT_STMTS: return sizeof(StmtRec);
  case SECT_EXPRS: return sizeof(ExprRec);
  case SECT_PROGRAM: return sizeof(ProgramRec);
  case SECT_STR_REFS: return sizeof(uint32_t);
  case SECT_KV_PAIRS: return sizeof(KvPairRec);
  case SECT_FIELDS: return sizeof(FieldRec);
  case SECT_METHODS: return sizeof(MethodSlotRec);
  case SECT_PARAMS: return sizeof(ParamRec);
  case SECT_CAPTURES: return sizeof(CaptureRec);
  case SECT_ECS_SYSTEMS: return sizeof(EcsSystemRec);
  case SECT_ECS_ACCESSES: return sizeof(EcsQueryParamRec);
  case SECT_ECS_FILTERS: return sizeof(EcsFilterCompRec);
  case SECT_GPU_KERNELS: return sizeof(GpuKernelRec);
  case SECT_GPU_BINDINGS: return sizeof(GpuBindingRec);
  case SECT_GPU_SHARED: return sizeof(GpuSharedRec);
  case SECT_SWITCH_CASES: return sizeof(SwitchCaseRec);
  case SECT_OBJ_PROPS: return sizeof(ObjPropRec);
  case SECT_STMT_REFS: return sizeof(uint32_t);
  case SECT_EXPR_REFS: return sizeof(uint32_t);
  case SECT_CODE_UNITS: return sizeof(uint16_t);
  case SECT_ECS_SYSTEM_V3: return sizeof(EcsSystemV3Rec);
  case SECT_FIELD_META: return sizeof(FieldMetaRec);
  case SECT_FN_META: return sizeof(FnMetaRec);
  case SECT_UNION_VARIANTS: return sizeof(UnionVariantRec);
  case SECT_EXPR_TYPE_ARGS: return sizeof(ExprTypeArgsRec);
  default: return 0;
  }
}

const char *phaseFromEnum(uint8_t v) {
  switch (v) {
  case DIAG_PHASE_PARSE: return "parse";
  case DIAG_PHASE_TYPECHECK: return "typecheck";
  case DIAG_PHASE_HIR: return "hir";
  case DIAG_PHASE_BORROW: return "borrow";
  case DIAG_PHASE_EFFECT: return "effect";
  case DIAG_PHASE_VERIFY: return "verify";
  case DIAG_PHASE_MODULE: return "module";
  default: return "";
  }
}

const char *severityFromEnum(uint8_t v) {
  switch (v) {
  case DIAG_SEV_WARNING: return "warning";
  case DIAG_SEV_INFO: return "info";
  case DIAG_SEV_HINT: return "hint";
  case DIAG_SEV_ERROR:
  default: return "error";
  }
}

struct SectionView {
  bool present = false;
  uint32_t itemCount = 0;
  uint32_t offset = 0;
  uint32_t byteLen = 0;
};

struct BinHirDecoder {
  const uint8_t *data = nullptr;
  size_t len = 0;
  std::string err;

  std::array<SectionView, SECT_MAX_ID + 1> sections{};
  std::vector<llvm::StringRef> strings;
  std::vector<uint8_t> usedExpr;
  std::vector<uint8_t> usedStmt;
  std::map<uint32_t, EcsSystemV3Rec> ecsV3BySysId;
  std::map<uint32_t, FieldMetaRec> fieldMetaByFieldId;
  std::map<uint32_t, FnMetaRec> fnMetaByFnId;
  std::map<uint32_t, std::vector<UnionVariantRec>> unionVarsByTypeId;
  std::map<uint32_t, ExprTypeArgsRec> exprTypeArgsByExprId;
  uint64_t decodedItemsBudget = 0;
  uint64_t decodedBytesBudget = 0;

  static constexpr uint64_t kMaxDecodedItems = 4ULL * 1024ULL * 1024ULL;
  static constexpr uint64_t kMaxDecodedBytes = 256ULL * 1024ULL * 1024ULL;

  bool consumeBudget(uint64_t items, uint64_t bytes) {
    if (items > kMaxDecodedItems - decodedItemsBudget ||
        bytes > kMaxDecodedBytes - decodedBytesBudget) {
      return fail("decoded payload exceeds amplification budget");
    }
    decodedItemsBudget += items;
    decodedBytesBudget += bytes;
    return true;
  }

  bool fail(llvm::StringRef msg) {
    if (err.empty()) {
      err = "[tsfg-binhir-decode] " + msg.str();
    }
    return false;
  }

  template <typename T>
  bool readRec(SectionId sid, uint32_t idx, T &out) {
    const auto &sv = sections[sid];
    if (!sv.present || idx >= sv.itemCount) {
      return fail("record index out of bounds");
    }
    const size_t pos = static_cast<size_t>(sv.offset) + static_cast<size_t>(idx) * sizeof(T);
    if (pos + sizeof(T) > len) {
      return fail("record byte offset out of bounds");
    }
    std::memcpy(&out, data + pos, sizeof(T));
    return true;
  }

  bool checkSlice(SectionId sid, uint32_t first, uint32_t count) {
    if (count == 0) {
      if (first == 0) return true;
      return first <= sections[sid].itemCount || fail("empty slice offset out of bounds");
    }
    const auto &sv = sections[sid];
    if (!sv.present || first > sv.itemCount || count > sv.itemCount - first) {
      return fail("table slice out of bounds");
    }
    return consumeBudget(count, static_cast<uint64_t>(count) * 8ULL);
  }

  bool readStr(uint32_t strId, std::string &out) {
    if (strId >= strings.size()) {
      return fail("string id out of bounds");
    }
    if (!consumeBudget(1, strings[strId].size())) return false;
    out.assign(strings[strId].data(), strings[strId].size());
    return true;
  }

  bool readStrRef(uint32_t strId, llvm::StringRef &out) {
    if (strId >= strings.size()) {
      return fail("string id out of bounds");
    }
    out = strings[strId];
    return true;
  }

  bool readStrVec(uint32_t first, uint32_t count, std::vector<std::string> &out) {
    out.clear();
    if (!checkSlice(SECT_STR_REFS, first, count)) return false;
    out.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
      uint32_t sid = 0;
      if (!readRec(SECT_STR_REFS, first + i, sid)) return false;
      std::string s;
      if (!readStr(sid, s)) return false;
      out.push_back(std::move(s));
    }
    return true;
  }

  bool readKvMap(uint32_t first, uint32_t count, std::map<std::string, std::string> &out) {
    out.clear();
    if (!checkSlice(SECT_KV_PAIRS, first, count)) return false;
    for (uint32_t i = 0; i < count; ++i) {
      KvPairRec kv{};
      if (!readRec(SECT_KV_PAIRS, first + i, kv)) return false;
      std::string k, v;
      if (!readStr(kv.key_str, k) || !readStr(kv.val_str, v)) return false;
      out[std::move(k)] = std::move(v);
    }
    return true;
  }

  bool readSpan(uint32_t spanId, HirSpan &out) {
    out = HirSpan{};
    if (spanId == kInvalidId) return true;
    SpanRec rec{};
    if (!readRec(SECT_SPANS, spanId, rec)) return false;
    if (!readStr(rec.file_str, out.file)) return false;
    out.start = rec.start;
    out.end = rec.end;
    out.startLine = rec.start_line;
    out.startCol = rec.start_col;
    out.endLine = rec.end_line;
    out.endCol = rec.end_col;
    return true;
  }

  bool parseStringsSection() {
    const auto &sv = sections[SECT_STRINGS];
    if (!sv.present) {
      strings.clear();
      return true;
    }
    if (sv.byteLen < 4u) return fail("SECT_STRINGS truncated (< 4 bytes)");
    uint32_t count = 0;
    std::memcpy(&count, data + sv.offset, 4u);
    if (count != sv.itemCount) return fail("SECT_STRINGS count disagrees with section header");
    if (count > kMaxRecordsPerSection) return fail("SECT_STRINGS count exceeds cap");

    const uint64_t offsetsBytes = (static_cast<uint64_t>(count) + 1ULL) * 4ULL;
    if (4ULL + offsetsBytes > sv.byteLen) return fail("SECT_STRINGS offset table truncated");

    const uint32_t dataStart = sv.offset + 4u + static_cast<uint32_t>(offsetsBytes);
    const uint32_t dataBytes = sv.byteLen - 4u - static_cast<uint32_t>(offsetsBytes);

    uint32_t prevOff = 0;
    std::memcpy(&prevOff, data + sv.offset + 4u, 4u);
    if (prevOff != 0u) return fail("SECT_STRINGS offsets[0] must be 0");

    strings.clear();
    strings.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
      uint32_t nextOff = 0;
      std::memcpy(&nextOff, data + sv.offset + 4u + (static_cast<size_t>(i) + 1u) * 4u, 4u);
      if (nextOff < prevOff || nextOff > dataBytes) {
        return fail("SECT_STRINGS offset monotonic/bounds check failed");
      }
      const size_t slen = static_cast<size_t>(nextOff - prevOff);
      const uint8_t *sp = data + dataStart + prevOff;
      if (!isValidUtf8(sp, slen)) {
        return fail("SECT_STRINGS contains invalid UTF-8");
      }
      strings.emplace_back(reinterpret_cast<const char *>(sp), slen);
      prevOff = nextOff;
    }
    if (prevOff != dataBytes) {
      return fail("SECT_STRINGS trailing bytes after final offset");
    }
    return true;
  }

  bool decodeExpr(uint32_t exprId, uint32_t depth, std::unique_ptr<HirExpr> &out) {
    out.reset();
    if (exprId == kInvalidId) return true;
    if (depth > kMaxAstDepth) return fail("expression nesting exceeds max AST depth");
    if (exprId >= usedExpr.size()) return fail("expr id out of bounds");
    if (usedExpr[exprId] != 0) return fail("cyclic or aliased expr reference detected");
    usedExpr[exprId] = 1;

    ExprRec rec{};
    if (!readRec(SECT_EXPRS, exprId, rec)) return false;

    auto e = std::make_unique<HirExpr>();
    if (!readStr(rec.kind_str, e->kind) || !readStr(rec.type_str, e->type) ||
        !readStr(rec.op_str, e->op) || !readStr(rec.name_str, e->name) ||
        !readStr(rec.target_str, e->target) || !readStr(rec.int_val_str, e->intVal) ||
        !readStr(rec.float_val_str, e->floatVal) || !readStr(rec.float_bits_str, e->floatBits) ||
        !readStr(rec.str_val_str, e->strVal) || !readStr(rec.owner_type_str, e->ownerType) ||
        !readStr(rec.conv_kind_str, e->convKind)) {
      return false;
    }

    e->boolVal = (rec.flags & kExprFlagBoolVal) != 0;
    e->prefix = (rec.flags & kExprFlagPrefix) != 0;
    e->optional = (rec.flags & kExprFlagOptional) != 0;
    e->delegate = (rec.flags & kExprFlagDelegate) != 0;
    if (auto it = exprTypeArgsByExprId.find(exprId); it != exprTypeArgsByExprId.end()) {
      if (!readStrVec(it->second.type_args_first, it->second.type_args_count, e->typeArgs)) return false;
    }

    if (rec.code_units_count > 0) {
      if (!checkSlice(SECT_CODE_UNITS, rec.code_units_first, rec.code_units_count)) return false;
      e->codeUnits.resize(rec.code_units_count);
      const size_t pos = static_cast<size_t>(sections[SECT_CODE_UNITS].offset) +
                         static_cast<size_t>(rec.code_units_first) * sizeof(uint16_t);
      std::memcpy(e->codeUnits.data(), data + pos, static_cast<size_t>(rec.code_units_count) * sizeof(uint16_t));
    }

    e->envDepth = rec.env_depth;
    e->envSlot = rec.env_slot;
    e->fieldIndex = rec.field_index;
    e->vtableSlot = rec.vtable_slot;

    if (!decodeExpr(rec.left_expr_id, depth + 1, e->left) ||
        !decodeExpr(rec.right_expr_id, depth + 1, e->right) ||
        !decodeExpr(rec.cond_expr_id, depth + 1, e->cond) ||
        !decodeExpr(rec.then_expr_id, depth + 1, e->thenExpr) ||
        !decodeExpr(rec.else_expr_id, depth + 1, e->elseExpr) ||
        !decodeExpr(rec.receiver_expr_id, depth + 1, e->receiver)) {
      return false;
    }

    if (rec.args_count > 0) {
      if (!checkSlice(SECT_EXPR_REFS, rec.args_first, rec.args_count)) return false;
      e->args.reserve(rec.args_count);
      for (uint32_t i = 0; i < rec.args_count; ++i) {
        uint32_t argId = kInvalidId;
        if (!readRec(SECT_EXPR_REFS, rec.args_first + i, argId)) return false;
        if (argId == kInvalidId) {
          return fail("null expr reference (kInvalidId) in SECT_EXPR_REFS");
        }
        std::unique_ptr<HirExpr> argExpr;
        if (!decodeExpr(argId, depth + 1, argExpr)) return false;
        e->args.push_back(std::move(argExpr));
      }
    }

    if (rec.props_count > 0) {
      if (!checkSlice(SECT_OBJ_PROPS, rec.props_first, rec.props_count)) return false;
      e->props.reserve(rec.props_count);
      for (uint32_t i = 0; i < rec.props_count; ++i) {
        ObjPropRec pr{};
        if (!readRec(SECT_OBJ_PROPS, rec.props_first + i, pr)) return false;
        HirObjProp op;
        if (!readStr(pr.key_str, op.key)) return false;
        if (pr.value_expr_id == kInvalidId) {
          return fail("null value_expr_id (kInvalidId) in SECT_OBJ_PROPS");
        }
        if (!decodeExpr(pr.value_expr_id, depth + 1, op.value)) return false;
        op.spread = (pr.flags & kObjPropFlagSpread) != 0;
        e->props.push_back(std::move(op));
      }
    }

    if (!readSpan(rec.span_id, e->span)) return false;
    out = std::move(e);
    return true;
  }

  bool decodeStmtList(uint32_t first, uint32_t count, uint32_t depth, std::vector<HirStmt> &out) {
    out.clear();
    if (!checkSlice(SECT_STMT_REFS, first, count)) return false;
    out.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
      uint32_t stmtId = kInvalidId;
      if (!readRec(SECT_STMT_REFS, first + i, stmtId)) return false;
      HirStmt st;
      if (!decodeStmt(stmtId, depth, st)) return false;
      out.push_back(std::move(st));
    }
    return true;
  }

  bool decodeStmt(uint32_t stmtId, uint32_t depth, HirStmt &out) {
    if (depth > kMaxAstDepth) return fail("statement nesting exceeds max AST depth");
    if (stmtId >= usedStmt.size()) return fail("stmt id out of bounds");
    if (usedStmt[stmtId] != 0) return fail("cyclic or aliased stmt reference detected");
    usedStmt[stmtId] = 1;

    StmtRec rec{};
    if (!readRec(SECT_STMTS, stmtId, rec)) return false;

    out = HirStmt{};
    if (!readStr(rec.kind_str, out.kind) || !readStr(rec.name_str, out.name) ||
        !readStr(rec.type_str, out.type) || !readStr(rec.label_str, out.label) ||
        !readStr(rec.catch_var_str, out.catchVar) || !readStr(rec.catch_type_str, out.catchType)) {
      return false;
    }

    out.mutableVar = (rec.flags & kStmtFlagMutable) != 0;
    out.captured = (rec.flags & kStmtFlagCaptured) != 0;
    out.hasCatch = (rec.flags & kStmtFlagHasCatch) != 0;
    out.freshEnv = (rec.flags & kStmtFlagFreshEnv) != 0;
    out.envSlot = (!out.captured && rec.env_slot == 0) ? -1 : rec.env_slot;

    if (!decodeExpr(rec.expr_id, depth + 1, out.expr)) return false;
    if (rec.init_stmt_id != kInvalidId) {
      auto initSt = std::make_unique<HirStmt>();
      if (!decodeStmt(rec.init_stmt_id, depth + 1, *initSt)) return false;
      out.init = std::move(initSt);
    }
    if (!decodeExpr(rec.cond_expr_id, depth + 1, out.cond) ||
        !decodeExpr(rec.update_expr_id, depth + 1, out.update)) {
      return false;
    }

    if (!decodeStmtList(rec.then_first, rec.then_count, depth + 1, out.thenStmts) ||
        !decodeStmtList(rec.else_first, rec.else_count, depth + 1, out.elseStmts) ||
        !decodeStmtList(rec.body_first, rec.body_count, depth + 1, out.body) ||
        !decodeStmtList(rec.catch_body_first, rec.catch_body_count, depth + 1, out.catchBody) ||
        !decodeStmtList(rec.finally_first, rec.finally_count, depth + 1, out.finallyBody)) {
      return false;
    }

    if (rec.cases_count > 0) {
      if (!checkSlice(SECT_SWITCH_CASES, rec.cases_first, rec.cases_count)) return false;
      out.cases.reserve(rec.cases_count);
      for (uint32_t i = 0; i < rec.cases_count; ++i) {
        SwitchCaseRec cr{};
        if (!readRec(SECT_SWITCH_CASES, rec.cases_first + i, cr)) return false;
        HirSwitchCase sc;
        if (!decodeExpr(cr.test_expr_id, depth + 1, sc.test) ||
            !decodeStmtList(cr.body_first, cr.body_count, depth + 1, sc.body) ||
            !readSpan(cr.span_id, sc.span)) {
          return false;
        }
        out.cases.push_back(std::move(sc));
      }
    }

    if (!readStrVec(rec.iter_vars_first, rec.iter_vars_count, out.iterVars) ||
        !readStrVec(rec.iter_types_first, rec.iter_types_count, out.iterTypes) ||
        !readSpan(rec.span_id, out.span)) {
      return false;
    }
    return true;
  }

  bool decodeFieldList(uint32_t first, uint32_t count, std::vector<HirField> &out) {
    out.clear();
    if (!checkSlice(SECT_FIELDS, first, count)) return false;
    out.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
      FieldRec rec{};
      if (!readRec(SECT_FIELDS, first + i, rec)) return false;
      HirField f;
      if (!readStr(rec.name_str, f.name) || !readStr(rec.type_str, f.type)) return false;
      f.index = rec.index;
      f.readonly = (rec.flags & kFieldFlagReadonly) != 0;
      f.optional = (rec.flags & kFieldFlagOptional) != 0;
      f.isStatic = (rec.flags & kFieldFlagStatic) != 0;
      if (auto it = fieldMetaByFieldId.find(first + i); it != fieldMetaByFieldId.end()) {
        const auto &fm = it->second;
        f.netSync = (fm.flags & kFieldMetaNetSync) != 0;
        f.hasNetBits = (fm.flags & kFieldMetaHasNetBits) != 0;
        f.netBits = fm.net_bits;
        f.hasNetQuantize = (fm.flags & kFieldMetaHasNetQuantize) != 0;
        f.quantMin = fm.quant_min;
        f.quantMax = fm.quant_max;
        f.quantStep = fm.quant_step;
      }
      if (!decodeExpr(rec.default_expr_id, 0, f.defaultVal) || !readSpan(rec.span_id, f.span)) {
        return false;
      }
      out.push_back(std::move(f));
    }
    return true;
  }

  bool decodeParamList(uint32_t first, uint32_t count, std::vector<HirParam> &out) {
    out.clear();
    if (!checkSlice(SECT_PARAMS, first, count)) return false;
    out.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
      ParamRec rec{};
      if (!readRec(SECT_PARAMS, first + i, rec)) return false;
      HirParam p;
      if (!readStr(rec.name_str, p.name) || !readStr(rec.type_str, p.type)) return false;
      p.optional = (rec.flags & kParamFlagOptional) != 0;
      p.captured = (rec.flags & kParamFlagCaptured) != 0;
      p.envSlot = (!p.captured && rec.env_slot == 0) ? -1 : rec.env_slot;
      if (!decodeExpr(rec.default_expr_id, 0, p.defaultVal) || !readSpan(rec.span_id, p.span)) {
        return false;
      }
      out.push_back(std::move(p));
    }
    return true;
  }

  bool decodeCaptureList(uint32_t first, uint32_t count, std::vector<HirCapture> &out) {
    out.clear();
    if (!checkSlice(SECT_CAPTURES, first, count)) return false;
    out.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
      CaptureRec rec{};
      if (!readRec(SECT_CAPTURES, first + i, rec)) return false;
      HirCapture c;
      if (!readStr(rec.name_str, c.name) || !readStr(rec.type_str, c.type)) return false;
      c.slotIndex = rec.slot_index;
      c.mutableVar = (rec.flags & kCaptureFlagMutable) != 0;
      c.depth = rec.depth;
      out.push_back(std::move(c));
    }
    return true;
  }

  bool decodeEcsFilters(uint32_t first, uint32_t count, std::vector<HirEcsFilterComponent> &out) {
    out.clear();
    if (!checkSlice(SECT_ECS_FILTERS, first, count)) return false;
    out.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
      EcsFilterCompRec rec{};
      if (!readRec(SECT_ECS_FILTERS, first + i, rec)) return false;
      HirEcsFilterComponent fc;
      if (!readStr(rec.component_str, fc.component) || !readStr(rec.component_id_str, fc.componentId)) {
        return false;
      }
      out.push_back(std::move(fc));
    }
    return true;
  }

  bool decodeDiagnostics(std::vector<HirDiagnostic> &out) {
    out.clear();
    const auto &sv = sections[SECT_DIAGS];
    if (!sv.present || sv.itemCount == 0) return true;
    out.reserve(sv.itemCount);
    for (uint32_t i = 0; i < sv.itemCount; ++i) {
      DiagRec rec{};
      if (!readRec(SECT_DIAGS, i, rec)) return false;
      HirDiagnostic d;
      llvm::StringRef phaseRef, sevRef;
      if (!readStr(rec.code_str, d.code) || !readStr(rec.rule_str, d.ruleId) ||
          !readStrRef(rec.phase_str, phaseRef) || !readStrRef(rec.severity_str, sevRef) ||
          !readStr(rec.message_str, d.message) || !readSpan(rec.span_id, d.span)) {
        return false;
      }
      d.phase = !phaseRef.empty() ? phaseRef.str() : phaseFromEnum(rec.phase_u8);
      d.severity = !sevRef.empty() ? sevRef.str() : severityFromEnum(rec.severity_u8);
      out.push_back(std::move(d));
    }
    return true;
  }

  bool run(HirProgram &out) {
    if (!data && len > 0) return fail("null buffer pointer");
    if (len < kHeaderBytes) return fail("buffer smaller than 64-byte TSFGHIR2 header");
    if (len > kMaxFileBytes) return fail("buffer exceeds 128MiB hard cap");

    FileHeader hdr{};
    std::memcpy(&hdr, data, sizeof(hdr));
    if (std::memcmp(hdr.magic, kMagic, 8) != 0) return fail("invalid TSFGHIR2 magic");
    if (hdr.version_major != kVersionMajor || hdr.version_minor != kVersionMinor) {
      return fail("unsupported TSFGHIR2 version");
    }
    if (hdr.total_byte_len != static_cast<uint64_t>(len)) {
      return fail("total_byte_len does not match buffer length");
    }
    if (hdr.section_count > kMaxSectionCount) return fail("section_count exceeds hard cap");
    if ((hdr.flags & ~kFlagHasErrorDiags) != 0ULL) return fail("unknown TSFGHIR2 header flags");

    const uint64_t dirEnd = kHeaderBytes + static_cast<uint64_t>(hdr.section_count) * kSectionEntryBytes;
    if (dirEnd > len) return fail("section directory truncated");

    // Verify SHA-256 over bytes [64 .. end).
    const auto actualHash = sha256RawBytes(data + kHeaderBytes, len - kHeaderBytes);
    if (std::memcmp(actualHash.data(), hdr.payload_sha256, 32) != 0) {
      return fail("payload SHA-256 verification failed");
    }

    // Parse & validate section directory with strict non-overlap and alignment checks.
    std::vector<std::pair<uint32_t, uint32_t>> spans;
    spans.reserve(hdr.section_count);
    for (uint32_t i = 0; i < hdr.section_count; ++i) {
      SectionEntry se{};
      std::memcpy(&se, data + kHeaderBytes + static_cast<size_t>(i) * kSectionEntryBytes, sizeof(se));
      if (se.section_id == 0 || se.section_id > SECT_MAX_ID) return fail("unknown section id");
      if (sections[se.section_id].present) return fail("duplicate section id");
      if (se.item_count > kMaxRecordsPerSection) return fail("section item_count exceeds cap");
      if ((se.byte_offset & 3u) != 0u) return fail("section byte_offset is not 4-byte aligned");
      if (static_cast<uint64_t>(se.byte_offset) < dirEnd) return fail("section overlaps header/directory");
      const uint64_t endOff = static_cast<uint64_t>(se.byte_offset) + static_cast<uint64_t>(se.byte_len);
      if (endOff > len) return fail("section extends past end of buffer");

      if (se.section_id != SECT_STRINGS) {
        const uint32_t recSz = expectedRecordSize(se.section_id);
        if (recSz == 0 || static_cast<uint64_t>(se.item_count) * recSz != se.byte_len) {
          return fail("section byte_len disagrees with item_count * record_size");
        }
      }
      if (se.section_id == SECT_PROGRAM && se.item_count != 1u) {
        return fail("SECT_PROGRAM must contain exactly 1 record");
      }

      sections[se.section_id] = {true, se.item_count, se.byte_offset, se.byte_len};
      spans.emplace_back(se.byte_offset, se.byte_len);
    }

    std::sort(spans.begin(), spans.end());
    uint64_t prevEnd = dirEnd;
    for (const auto &[off, blen] : spans) {
      if (off < prevEnd) return fail("overlapping sections detected");
      prevEnd = static_cast<uint64_t>(off) + static_cast<uint64_t>(blen);
    }

    if (!parseStringsSection()) return false;

    out = HirProgram{};
    if (!decodeDiagnostics(out.diagnostics)) return false;

    if ((hdr.flags & kFlagHasErrorDiags) != 0ULL) {
      std::string msg = "[tsfg-unified-frontend-error] frontend status='error'";
      if (!out.diagnostics.empty()) {
        msg += ": [" + out.diagnostics[0].code + "] " + out.diagnostics[0].message;
      }
      err = std::move(msg);
      return false;
    }

    if (!sections[SECT_PROGRAM].present) {
      return fail("missing required SECT_PROGRAM");
    }

    usedExpr.assign(sections[SECT_EXPRS].itemCount, 0);
    usedStmt.assign(sections[SECT_STMTS].itemCount, 0);

    // Pre-index sparse v3/P0-P1 extension tables with strict bounds and duplicate checks.
    if (const auto &sv = sections[SECT_ECS_SYSTEM_V3]; sv.present && sv.itemCount > 0) {
      for (uint32_t i = 0; i < sv.itemCount; ++i) {
        EcsSystemV3Rec r{};
        if (!readRec(SECT_ECS_SYSTEM_V3, i, r)) return false;
        if (r.ecs_system_id >= sections[SECT_ECS_SYSTEMS].itemCount) {
          return fail("SECT_ECS_SYSTEM_V3 ecs_system_id out of bounds");
        }
        if ((r.flags & ~kEcsV3FlagRollbackSafe) != 0u || r.reserved != 0u) {
          return fail("SECT_ECS_SYSTEM_V3 invalid flags or non-zero reserved field");
        }
        if (!ecsV3BySysId.emplace(r.ecs_system_id, r).second) {
          return fail("SECT_ECS_SYSTEM_V3 duplicate ecs_system_id");
        }
      }
    }
    if (const auto &sv = sections[SECT_FIELD_META]; sv.present && sv.itemCount > 0) {
      constexpr uint32_t kAllFieldMetaFlags = kFieldMetaNetSync | kFieldMetaHasNetBits | kFieldMetaHasNetQuantize;
      for (uint32_t i = 0; i < sv.itemCount; ++i) {
        FieldMetaRec r{};
        if (!readRec(SECT_FIELD_META, i, r)) return false;
        if (r.field_id >= sections[SECT_FIELDS].itemCount) {
          return fail("SECT_FIELD_META field_id out of bounds");
        }
        if ((r.flags & ~kAllFieldMetaFlags) != 0u || r.reserved != 0u) {
          return fail("SECT_FIELD_META invalid flags or non-zero reserved field");
        }
        if (!fieldMetaByFieldId.emplace(r.field_id, r).second) {
          return fail("SECT_FIELD_META duplicate field_id");
        }
      }
    }
    if (const auto &sv = sections[SECT_FN_META]; sv.present && sv.itemCount > 0) {
      constexpr uint32_t kAllFnMetaFlags =
          kFnMetaIsTest | kFnMetaTestDualTier | kFnMetaHasMaxFuel | kFnMetaHasMaxAllocBytes |
          kFnMetaIsPropertyTest | kFnMetaRollbackSafe | kFnMetaIsCoroutine | kFnMetaIsValueCoroutine;
      for (uint32_t i = 0; i < sv.itemCount; ++i) {
        FnMetaRec r{};
        if (!readRec(SECT_FN_META, i, r)) return false;
        if (r.fn_id >= sections[SECT_FUNCTIONS].itemCount) {
          return fail("SECT_FN_META fn_id out of bounds");
        }
        if ((r.flags & ~kAllFnMetaFlags) != 0u || r.reserved != 0u) {
          return fail("SECT_FN_META invalid flags or non-zero reserved field");
        }
        if (!fnMetaByFnId.emplace(r.fn_id, r).second) {
          return fail("SECT_FN_META duplicate fn_id");
        }
      }
    }
    if (const auto &sv = sections[SECT_UNION_VARIANTS]; sv.present && sv.itemCount > 0) {
      for (uint32_t i = 0; i < sv.itemCount; ++i) {
        UnionVariantRec r{};
        if (!readRec(SECT_UNION_VARIANTS, i, r)) return false;
        if (r.type_id >= sections[SECT_TYPES].itemCount) {
          return fail("SECT_UNION_VARIANTS type_id out of bounds");
        }
        if (r.discriminant_bits != 8u && r.discriminant_bits != 16u) {
          return fail("SECT_UNION_VARIANTS discriminant_bits must be 8 or 16");
        }
        unionVarsByTypeId[r.type_id].push_back(r);
      }
      for (auto &[tid, vec] : unionVarsByTypeId) {
        std::sort(vec.begin(), vec.end(), [](const UnionVariantRec &a, const UnionVariantRec &b) {
          return a.variant_index < b.variant_index;
        });
        for (size_t vi = 1; vi < vec.size(); ++vi) {
          if (vec[vi].variant_index == vec[vi - 1].variant_index) {
            return fail("SECT_UNION_VARIANTS duplicate variant_index");
          }
          if (vec[vi].discriminant_str != vec[0].discriminant_str ||
              vec[vi].discriminant_bits != vec[0].discriminant_bits) {
            return fail("SECT_UNION_VARIANTS mismatched discriminant metadata for type");
          }
        }
      }
    }
    if (const auto &sv = sections[SECT_EXPR_TYPE_ARGS]; sv.present && sv.itemCount > 0) {
      for (uint32_t i = 0; i < sv.itemCount; ++i) {
        ExprTypeArgsRec r{};
        if (!readRec(SECT_EXPR_TYPE_ARGS, i, r)) return false;
        if (r.expr_id >= sections[SECT_EXPRS].itemCount) {
          return fail("SECT_EXPR_TYPE_ARGS expr_id out of bounds");
        }
        if (!exprTypeArgsByExprId.emplace(r.expr_id, r).second) {
          return fail("SECT_EXPR_TYPE_ARGS duplicate expr_id");
        }
      }
    }

    ProgramRec progRec{};
    if (!readRec(SECT_PROGRAM, 0, progRec)) return false;
    if (!readStr(progRec.schema_version_str, out.schemaVersion) ||
        !readStr(progRec.target_str, out.target) ||
        !readStr(progRec.root_file_str, out.rootFile) ||
        !readStrVec(progRec.init_order_first, progRec.init_order_count, out.initOrder) ||
        !readKvMap(progRec.exports_first, progRec.exports_count, out.exports) ||
        !readStr(progRec.static_schema_key_str, out.staticSchemaKey) ||
        !readStr(progRec.static_schema_hash_str, out.staticSchemaHash) ||
        !readStr(progRec.abi_hash_str, out.abiHash)) {
      return false;
    }
    if (!out.schemaVersion.empty() && out.schemaVersion != "tsfg.hir.v1" &&
        out.schemaVersion != "tsfg.hir.v2") {
      err = "[tsfg-unified-schema] unsupported HIR schemaVersion: " + out.schemaVersion;
      return false;
    }
    if (out.target.empty()) out.target = "windows-x86_64-msvc";
    if (out.rootFile.empty()) out.rootFile = "/src/main.ts";

    // Decode modules.
    if (const auto &sv = sections[SECT_MODULES]; sv.present && sv.itemCount > 0) {
      out.modules.reserve(sv.itemCount);
      for (uint32_t i = 0; i < sv.itemCount; ++i) {
        ModuleRec rec{};
        if (!readRec(SECT_MODULES, i, rec)) return false;
        HirModule hm;
        if (!readStr(rec.path_str, hm.path) ||
            !readStrVec(rec.imports_first, rec.imports_count, hm.imports) ||
            !readKvMap(rec.exports_first, rec.exports_count, hm.exports) ||
            !readStr(rec.init_fn_id_str, hm.initFnId) ||
            !readStrVec(rec.global_ids_first, rec.global_ids_count, hm.globalIds)) {
          return false;
        }
        out.modules.push_back(std::move(hm));
      }
    }

    // Decode types.
    if (const auto &sv = sections[SECT_TYPES]; sv.present && sv.itemCount > 0) {
      out.types.reserve(sv.itemCount);
      for (uint32_t i = 0; i < sv.itemCount; ++i) {
        TypeDeclRec rec{};
        if (!readRec(SECT_TYPES, i, rec)) return false;
        HirTypeDecl td;
        if (!readStr(rec.id_str, td.id) || !readStr(rec.name_str, td.name) ||
            !readStr(rec.kind_str, td.kind) || !readStr(rec.module_path_str, td.modulePath) ||
            !readStr(rec.base_class_str, td.baseClass) ||
            !readStrVec(rec.implements_first, rec.implements_count, td.implements) ||
            !decodeFieldList(rec.fields_first, rec.fields_count, td.fields) ||
            !decodeFieldList(rec.static_fields_first, rec.static_fields_count, td.staticFields) ||
            !readStr(rec.constructor_id_str, td.constructorId) ||
            !readStrVec(rec.impl_classes_first, rec.impl_classes_count, td.implementingClasses) ||
            !readStr(rec.layout_hash_str, td.layoutHash) ||
            !readSpan(rec.span_id, td.span)) {
          return false;
        }
        if (td.id.empty() && !td.name.empty()) td.id = td.name;
        td.numericTypeId = rec.numeric_type_id;
        td.isAbi = (rec.flags & kTypeFlagIsAbi) != 0;
        if (rec.methods_count > 0) {
          if (!checkSlice(SECT_METHODS, rec.methods_first, rec.methods_count)) return false;
          td.methods.reserve(rec.methods_count);
          for (uint32_t mi = 0; mi < rec.methods_count; ++mi) {
            MethodSlotRec mr{};
            if (!readRec(SECT_METHODS, rec.methods_first + mi, mr)) return false;
            HirMethodSlot ms;
            if (!readStr(mr.name_str, ms.name) || !readStr(mr.function_id_str, ms.functionId) ||
                !readStr(mr.kind_str, ms.kind) ||
                !readStrVec(mr.param_types_first, mr.param_types_count, ms.paramTypes) ||
                !readStr(mr.return_type_str, ms.returnType)) {
              return false;
            }
            ms.vtableSlot = mr.vtable_slot;
            ms.isOverride = (mr.flags & kMethodFlagOverride) != 0;
            ms.optional = (mr.flags & kMethodFlagOptional) != 0;
            td.methods.push_back(std::move(ms));
          }
        }
        if (auto it = unionVarsByTypeId.find(i); it != unionVarsByTypeId.end() && !it->second.empty()) {
          const auto &vec = it->second;
          if (!readStr(vec[0].discriminant_str, td.discriminantField)) return false;
          td.discriminantBits = vec[0].discriminant_bits;
          td.variants.reserve(vec.size());
          for (const auto &uvr : vec) {
            HirUnionVariant uv;
            if (!readStr(uvr.variant_name_str, uv.name) ||
                !readStr(uvr.variant_type_str, uv.type)) {
              return false;
            }
            uv.tagValue = uvr.tag_value;
            td.variants.push_back(std::move(uv));
          }
        }
        out.types.push_back(std::move(td));
      }
    }

    // Decode globals.
    if (const auto &sv = sections[SECT_GLOBALS]; sv.present && sv.itemCount > 0) {
      out.globals.reserve(sv.itemCount);
      for (uint32_t i = 0; i < sv.itemCount; ++i) {
        GlobalRec rec{};
        if (!readRec(SECT_GLOBALS, i, rec)) return false;
        HirGlobal hg;
        if (!readStr(rec.id_str, hg.id) || !readStr(rec.name_str, hg.name) ||
            !readStr(rec.module_path_str, hg.modulePath) || !readStr(rec.type_str, hg.type) ||
            !decodeExpr(rec.init_expr_id, 0, hg.initExpr) || !readSpan(rec.span_id, hg.span)) {
          return false;
        }
        hg.slotIndex = rec.slot_index;
        hg.mutableVar = (rec.flags & kGlobalFlagMutable) != 0;
        hg.exported = (rec.flags & kGlobalFlagExported) != 0;
        out.globals.push_back(std::move(hg));
      }
    }

    // Decode functions.
    if (const auto &sv = sections[SECT_FUNCTIONS]; sv.present && sv.itemCount > 0) {
      out.functions.reserve(sv.itemCount);
      for (uint32_t i = 0; i < sv.itemCount; ++i) {
        FunctionRec rec{};
        if (!readRec(SECT_FUNCTIONS, i, rec)) return false;
        HirFunction hf;
        if (!readStr(rec.id_str, hf.id) || !readStr(rec.name_str, hf.name) ||
            !readStr(rec.kind_str, hf.kind) || !readStr(rec.module_path_str, hf.modulePath) ||
            !readStr(rec.owner_class_str, hf.ownerClass) ||
            !readStr(rec.parent_fn_id_str, hf.parentFnId) ||
            !decodeParamList(rec.params_first, rec.params_count, hf.params) ||
            !readStr(rec.return_type_str, hf.returnType) ||
            !decodeCaptureList(rec.captures_first, rec.captures_count, hf.captures) ||
            !decodeCaptureList(rec.own_env_first, rec.own_env_count, hf.ownEnvSlots) ||
            !readStrVec(rec.markers_first, rec.markers_count, hf.markers) ||
            !readStrVec(rec.effects_first, rec.effects_count, hf.effects) ||
            !readStrVec(rec.direct_calls_first, rec.direct_calls_count, hf.directCalls) ||
            !readStr(rec.sig_key_str, hf.signatureKey) ||
            !readStr(rec.sig_hash_str, hf.signatureHash) ||
            !readStr(rec.effect_hash_str, hf.effectHash) ||
            !readStr(rec.capture_layout_hash_str, hf.captureLayoutHash)) {
          return false;
        }
        if (hf.returnType.empty()) hf.returnType = "void";
        hf.exported = (rec.flags & kFnFlagExported) != 0;
        hf.isAbi = (rec.flags & kFnFlagIsAbi) != 0;
        hf.needsEnv = (rec.flags & kFnFlagNeedsEnv) != 0;
        hf.isGenerator = (rec.flags & kFnFlagGenerator) != 0;
        if (auto it = fnMetaByFnId.find(i); it != fnMetaByFnId.end()) {
          const auto &mr = it->second;
          HirFnMeta meta;
          meta.isTest = (mr.flags & kFnMetaIsTest) != 0;
          meta.testDualTier = (mr.flags & kFnMetaTestDualTier) != 0;
          meta.hasMaxFuel = (mr.flags & kFnMetaHasMaxFuel) != 0;
          meta.hasMaxAllocBytes = (mr.flags & kFnMetaHasMaxAllocBytes) != 0;
          meta.isPropertyTest = (mr.flags & kFnMetaIsPropertyTest) != 0;
          meta.rollbackSafe = (mr.flags & kFnMetaRollbackSafe) != 0;
          meta.isCoroutine = (mr.flags & kFnMetaIsCoroutine) != 0;
          meta.isValueCoroutine = (mr.flags & kFnMetaIsValueCoroutine) != 0;
          meta.maxFuel = mr.max_fuel;
          meta.maxAllocBytes = mr.max_alloc_bytes;
          meta.propertyRuns = mr.property_runs;
          hf.fnMeta = meta;
        }

        if (rec.ecs_system_id != kInvalidId) {
          EcsSystemRec er{};
          if (!readRec(SECT_ECS_SYSTEMS, rec.ecs_system_id, er)) return false;
          HirEcsSystem es;
          if (!readStr(er.name_str, es.name) || !readStr(er.query_param_str, es.queryParam) ||
              !readStr(er.command_param_str, es.commandParam) ||
              !decodeEcsFilters(er.with_first, er.with_count, es.withComponents) ||
              !decodeEcsFilters(er.without_first, er.without_count, es.withoutComponents) ||
              !decodeEcsFilters(er.changed_first, er.changed_count, es.changedComponents) ||
              !decodeParamList(er.scalar_params_first, er.scalar_params_count, es.scalarParams)) {
            return false;
          }
          if (er.accesses_count > 0) {
            if (!checkSlice(SECT_ECS_ACCESSES, er.accesses_first, er.accesses_count)) return false;
            es.accesses.reserve(er.accesses_count);
            for (uint32_t ai = 0; ai < er.accesses_count; ++ai) {
              EcsQueryParamRec ar{};
              if (!readRec(SECT_ECS_ACCESSES, er.accesses_first + ai, ar)) return false;
              HirEcsQueryParam qp;
              qp.paramIndex = ar.param_index;
              if (!readStr(ar.component_str, qp.component) ||
                  !readStr(ar.component_id_str, qp.componentId) ||
                  !readStr(ar.access_str, qp.access)) {
                return false;
              }
              es.accesses.push_back(std::move(qp));
            }
          }
          if (auto it = ecsV3BySysId.find(rec.ecs_system_id); it != ecsV3BySysId.end()) {
            const auto &v3 = it->second;
            if (!readStr(v3.stage_str, es.stage) ||
                !readStrVec(v3.before_first, v3.before_count, es.before) ||
                !readStrVec(v3.after_first, v3.after_count, es.after) ||
                !readStr(v3.on_add_str, es.onAdd) ||
                !readStr(v3.on_remove_str, es.onRemove) ||
                !readStr(v3.hierarchy_rel_str, es.hierarchyRelation) ||
                !decodeEcsFilters(v3.pairs_first, v3.pairs_count, es.pairs)) {
              return false;
            }
            es.rollbackSafe = (v3.flags & kEcsV3FlagRollbackSafe) != 0;
          }
          hf.ecsSystem = std::move(es);
        }

        if (rec.gpu_kernel_id != kInvalidId) {
          GpuKernelRec gr{};
          if (!readRec(SECT_GPU_KERNELS, rec.gpu_kernel_id, gr)) return false;
          HirGpuKernel gk;
          if (!readStr(gr.name_str, gk.name)) return false;
          gk.workgroupSize = gr.workgroup_size > 0 ? gr.workgroup_size : 1;
          if (gr.workgroup_dim_x == 0 && gr.workgroup_dim_y == 0 && gr.workgroup_dim_z == 0) {
            gk.workgroupDims = {gk.workgroupSize, 1, 1};
          } else {
            gk.workgroupDims = {gr.workgroup_dim_x, gr.workgroup_dim_y, gr.workgroup_dim_z};
          }
          if (gr.bindings_count > 0) {
            if (!checkSlice(SECT_GPU_BINDINGS, gr.bindings_first, gr.bindings_count)) return false;
            gk.bindings.reserve(gr.bindings_count);
            for (uint32_t bi = 0; bi < gr.bindings_count; ++bi) {
              GpuBindingRec br{};
              if (!readRec(SECT_GPU_BINDINGS, gr.bindings_first + bi, br)) return false;
              HirGpuBinding gb;
              gb.paramIndex = br.param_index;
              gb.binding = br.binding;
              if (!readStr(br.name_str, gb.name) ||
                  !readStr(br.address_space_str, gb.addressSpace) ||
                  !readStr(br.element_type_str, gb.elementType)) {
                return false;
              }
              gk.bindings.push_back(std::move(gb));
            }
          }
          if (gr.shared_count > 0) {
            if (!checkSlice(SECT_GPU_SHARED, gr.shared_first, gr.shared_count)) return false;
            gk.sharedBuffers.reserve(gr.shared_count);
            for (uint32_t si = 0; si < gr.shared_count; ++si) {
              GpuSharedRec sr{};
              if (!readRec(SECT_GPU_SHARED, gr.shared_first + si, sr)) return false;
              HirGpuWorkgroupShared gs;
              gs.count = sr.count;
              gs.byteSize = sr.byte_size;
              if (!readStr(sr.name_str, gs.name) || !readStr(sr.element_type_str, gs.elementType) ||
                  !readSpan(sr.span_id, gs.span)) {
                return false;
              }
              gk.sharedBuffers.push_back(std::move(gs));
            }
          }
          gk.totalSharedBytes = gr.total_shared_bytes;
          hf.gpuKernel = std::move(gk);
        }

        if (!decodeStmtList(rec.body_first, rec.body_count, 0, hf.body) ||
            !readSpan(rec.span_id, hf.span)) {
          return false;
        }
        promoteLeadingFastMathSentinel(hf);
        out.functions.push_back(std::move(hf));
      }
    }

    out.buildIndexes();
    return true;
  }
};

} // namespace

bool decodeHirProgramBin(const uint8_t *data, size_t len, HirProgram &out, std::string &errorOut) {
  BinHirDecoder dec;
  dec.data = data;
  dec.len = len;
  if (!dec.run(out)) {
    errorOut = std::move(dec.err);
    return false;
  }
  return true;
}

} // namespace tsfg::unified::binhir
