// SPDX-License-Identifier: MIT
// Internal coroutine HIR builders, ANF normalizer, and flat CFG builder shared by coro-lower.
#pragma once

#include "../unified-hir.h"
#include "coro-liveness.h"
#include <cstdint>
#include <map>
#include <memory>
#include <string>
#include <vector>

namespace tsfg::unified::coro_detail {

std::unique_ptr<HirExpr> cloneE(const HirExpr *e);
std::vector<HirStmt> cloneSL(const std::vector<HirStmt> &v);
std::unique_ptr<HirExpr> mkLocal(const std::string &name, const std::string &ty, const HirSpan &sp);
std::unique_ptr<HirExpr> mkU32(uint32_t v, const HirSpan &sp);
std::unique_ptr<HirExpr> mkI32(int32_t v, const HirSpan &sp);
std::unique_ptr<HirExpr> mkBool(bool v, const HirSpan &sp);
std::unique_ptr<HirExpr> mkNull(const HirSpan &sp);
std::unique_ptr<HirExpr> mkUndef(const HirSpan &sp);
std::unique_ptr<HirExpr> mkDefaultVal(llvm::StringRef ty, const HirSpan &sp);
std::unique_ptr<HirExpr> mkBin(const std::string &op, const std::string &ty,
                               std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r,
                               const HirSpan &sp);
std::unique_ptr<HirExpr> mkConv(const std::string &dstTy, const std::string &convKind,
                                std::unique_ptr<HirExpr> src, const HirSpan &sp);
std::unique_ptr<HirExpr> mkPropGet(std::unique_ptr<HirExpr> recv, const std::string &ownerTy,
                                   const std::string &fieldName, int32_t fieldIdx,
                                   const std::string &fieldTy, const HirSpan &sp);
HirStmt mkPropSetStmt(std::unique_ptr<HirExpr> recv, const std::string &ownerTy,
                      const std::string &fieldName, int32_t fieldIdx,
                      const std::string &fieldTy, std::unique_ptr<HirExpr> val,
                      const HirSpan &sp);
HirStmt mkVar(const std::string &name, const std::string &ty, bool mut,
              std::unique_ptr<HirExpr> init, const HirSpan &sp);
HirStmt mkAssign(const std::string &name, const std::string &ty,
                 std::unique_ptr<HirExpr> val, const HirSpan &sp);
HirStmt mkCoroLabel(const std::string &label, const HirSpan &sp);
HirStmt mkCoroGoto(const std::string &label, const HirSpan &sp);
HirStmt mkCoroCondBr(std::unique_ptr<HirExpr> cond, const std::string &thenLbl,
                     const std::string &elseLbl, const HirSpan &sp);
HirStmt mkCoroTrap(int32_t trapCode, const HirSpan &sp);
HirStmt mkReturn(std::unique_ptr<HirExpr> val, const HirSpan &sp);
std::unique_ptr<HirExpr> mkCall(const std::string &target, const std::string &name,
                                const std::string &retTy,
                                std::vector<std::unique_ptr<HirExpr>> args,
                                const HirSpan &sp);
std::unique_ptr<HirExpr> mkBitcast(const std::string &kind, const std::string &dstTy,
                                   std::unique_ptr<HirExpr> src, const HirSpan &sp);
std::string sanitizeId(llvm::StringRef s);
void parseCoroTypeArgs(llvm::StringRef ty, std::string &yOut, std::string &rOut, std::string &nOut);

// Step 1: ANF normalization around yield/yield* + Map/Set snapshot hoisting.
void normalizeCoroBody(const std::vector<HirParam> &params,
                       std::vector<HirStmt> &bodyInOut,
                       std::map<std::string, std::string> &varTypesOut);

// Step 2: Flatten ANF-normalized HIR into CoroCfg with semantic anchorKeys & finally/exc chains.
void buildCoroCfg(const HirProgram &prog,
                  const std::map<std::string, std::string> &varTypes,
                  std::vector<HirStmt> &normBody,
                  CoroCfg &outCfg);

} // namespace tsfg::unified::coro_detail
