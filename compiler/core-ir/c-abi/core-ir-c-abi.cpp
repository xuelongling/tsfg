// SPDX-License-Identifier: MIT
#include "tsfg_core_ir.h"
#include "c-abi/core-ir-context.h"
#include "unified-hir.h"
#include "unified/binhir/binhir-decode.h"
#include <memory>
#include <new>

namespace {

TsfgCoreIrByteSlice makeSlice(const std::vector<uint8_t> &vec) {
  if (vec.empty()) return {nullptr, 0};
  return {vec.data(), vec.size()};
}

TsfgCoreIrByteSlice makeStrSlice(const std::string &s) {
  if (s.empty()) return {nullptr, 0};
  return {reinterpret_cast<const uint8_t *>(s.data()), s.size()};
}

int32_t makeErrorResult(int32_t code, std::string msg, TsfgCoreIrResult **out_result) {
  if (out_result) {
    auto *res = new (std::nothrow) TsfgCoreIrResult();
    if (res) res->errorUtf8 = std::move(msg);
    *out_result = res;
  }
  return code;
}

} // namespace

extern "C" {

TSFG_CORE_IR_API uint32_t tsfg_core_ir_abi_version(void) {
  return TSFG_CORE_IR_ABI_VERSION;
}

TSFG_CORE_IR_API TsfgCoreIrContext *tsfg_core_ir_context_create(void) {
  return new (std::nothrow) TsfgCoreIrContext();
}

TSFG_CORE_IR_API void tsfg_core_ir_context_destroy(TsfgCoreIrContext *ctx) {
  delete ctx;
}

TSFG_CORE_IR_API int32_t tsfg_core_ir_compile_hir_bin(
    TsfgCoreIrContext *ctx,
    const uint8_t *hir_bin_ptr,
    size_t hir_bin_len,
    const TsfgCoreIrCompileOptions *opts,
    TsfgCoreIrResult **out_result) {
  if (!out_result) return TSFG_CORE_IR_ERR_INVALID_ARG;
  *out_result = nullptr;
  if (!ctx || !opts) {
    return makeErrorResult(TSFG_CORE_IR_ERR_INVALID_ARG,
                           "[tsfg-core-ir-abi] null context or options pointer", out_result);
  }
  if (!hir_bin_ptr || hir_bin_len == 0) {
    return makeErrorResult(TSFG_CORE_IR_ERR_PARSE,
                           "[tsfg-binhir-decode] empty or null TSFGHIR2 input buffer", out_result);
  }

  tsfg::unified::HirProgram prog;
  std::string decodeErr;
  if (!tsfg::unified::binhir::decodeHirProgramBin(hir_bin_ptr, hir_bin_len, prog, decodeErr)) {
    return makeErrorResult(TSFG_CORE_IR_ERR_PARSE, std::move(decodeErr), out_result);
  }

  auto *res = new (std::nothrow) TsfgCoreIrResult();
  if (!res) return TSFG_CORE_IR_ERR_EMIT;
  const int32_t rc = ctx->compileProgram(prog, *opts, *res);
  *out_result = res;
  return rc;
}

TSFG_CORE_IR_API int32_t tsfg_core_ir_compile_hir_json(
    TsfgCoreIrContext *ctx,
    const uint8_t *hir_json_ptr,
    size_t hir_json_len,
    const TsfgCoreIrCompileOptions *opts,
    TsfgCoreIrResult **out_result) {
  if (!out_result) return TSFG_CORE_IR_ERR_INVALID_ARG;
  *out_result = nullptr;
  if (!ctx || !opts) {
    return makeErrorResult(TSFG_CORE_IR_ERR_INVALID_ARG,
                           "[tsfg-core-ir-abi] null context or options pointer", out_result);
  }
  if (!hir_json_ptr || hir_json_len == 0) {
    return makeErrorResult(TSFG_CORE_IR_ERR_PARSE,
                           "[tsfg-unified-parse] empty or null HIR JSON input buffer", out_result);
  }

  tsfg::unified::HirProgram prog;
  std::string parseErr;
  llvm::StringRef text(reinterpret_cast<const char *>(hir_json_ptr), hir_json_len);
  if (!tsfg::unified::parseHirProgramJson(text, prog, parseErr)) {
    return makeErrorResult(TSFG_CORE_IR_ERR_PARSE, std::move(parseErr), out_result);
  }

  auto *res = new (std::nothrow) TsfgCoreIrResult();
  if (!res) return TSFG_CORE_IR_ERR_EMIT;
  const int32_t rc = ctx->compileProgram(prog, *opts, *res);
  *out_result = res;
  return rc;
}

TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_bytecode(const TsfgCoreIrResult *res) {
  return res ? makeSlice(res->bytecode) : TsfgCoreIrByteSlice{nullptr, 0};
}

TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_tmeta(const TsfgCoreIrResult *res) {
  return res ? makeSlice(res->tmeta) : TsfgCoreIrByteSlice{nullptr, 0};
}

TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_aot_obj(const TsfgCoreIrResult *res) {
  return res ? makeSlice(res->aotObj) : TsfgCoreIrByteSlice{nullptr, 0};
}

TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_aot_entry_obj(const TsfgCoreIrResult *res) {
  return res ? makeSlice(res->aotEntryObj) : TsfgCoreIrByteSlice{nullptr, 0};
}

TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_aot_meta(const TsfgCoreIrResult *res) {
  return res ? makeSlice(res->aotMeta) : TsfgCoreIrByteSlice{nullptr, 0};
}

TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_spirv(const TsfgCoreIrResult *res) {
  return res ? makeSlice(res->spirv) : TsfgCoreIrByteSlice{nullptr, 0};
}

TSFG_CORE_IR_API TsfgCoreIrByteSlice tsfg_core_ir_result_error_utf8(const TsfgCoreIrResult *res) {
  return res ? makeStrSlice(res->errorUtf8) : TsfgCoreIrByteSlice{nullptr, 0};
}

TSFG_CORE_IR_API void tsfg_core_ir_result_destroy(TsfgCoreIrResult *res) {
  delete res;
}

} // extern "C"
