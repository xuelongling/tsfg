// SPDX-License-Identifier: MIT
// Internal shared declarations for Wave P4-3 `VersionedCodec<T>` ("TSFGVC01").
#pragma once

#include "schema-codec-versioned.h"
#include "p4-value-containers.h"
#include "schema-codec-lower.h"
#include <algorithm>
#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

namespace tsfg::unified::vci {

inline constexpr uint32_t kVcMagic0 = 0x47465354u; // "TSFG" LE
inline constexpr uint32_t kVcMagic1 = 0x31304356u; // "VC01" LE
inline constexpr uint32_t kVcFormatVersion = 1u;

enum VcWireKind : uint8_t {
  VC_KIND_NONE = 0,
  VC_KIND_BOOL = 1,
  VC_KIND_I8 = 2,
  VC_KIND_U8 = 3,
  VC_KIND_I16 = 4,
  VC_KIND_U16 = 5,
  VC_KIND_I32 = 6,
  VC_KIND_U32 = 7,
  VC_KIND_I64 = 8,
  VC_KIND_U64 = 9,
  VC_KIND_F32 = 10,
  VC_KIND_F64 = 11,
  VC_KIND_FX32 = 12,
  VC_KIND_FX64 = 13,
  VC_KIND_STRUCT = 14,
  VC_KIND_FIXED_ARRAY = 15,
  VC_KIND_SMALL_VEC = 16,
  VC_KIND_BIT_SET = 17,
  VC_KIND_TAGGED_UNION = 18,
  VC_KIND_STRING = 19,
  VC_KIND_HANDLE = 20,
  VC_KIND_VEC2F = 21,
  VC_KIND_VEC3F = 22,
  VC_KIND_VEC4F = 23,
  VC_KIND_QUATF = 24,
  VC_KIND_MAT4F = 25,
  VC_KIND_VEC2FX = 26,
  VC_KIND_VEC3FX = 27,
  VC_KIND_F16 = 28,
};

uint32_t fnv1a32(llvm::StringRef s);
uint64_t fnv1a64Init();
void fnv1a64Feed(uint64_t &h, llvm::StringRef s);
void fnv1a64FeedByte(uint64_t &h, char c);
std::string toHex16(uint64_t v);
void addVcDiag(std::vector<HirDiagnostic> &diags, llvm::StringRef code,
               std::string msg, const HirSpan &span);
std::string sanitizeVcId(llvm::StringRef s);
uint32_t scalarWireWidth(VcWireKind wk);
bool canLosslesslyWiden(VcWireKind src, VcWireKind dst);
std::vector<VcWireKind> wideningSourcesFor(VcWireKind dst);
std::string normalizeFxStr(llvm::StringRef t);

std::unique_ptr<HirExpr> mkLocal(const std::string &n, const std::string &ty, const HirSpan &sp);
std::unique_ptr<HirExpr> mkBool(bool v, const HirSpan &sp);
std::unique_ptr<HirExpr> mkI32(int32_t v, const HirSpan &sp);
std::unique_ptr<HirExpr> mkI64(int64_t v, const HirSpan &sp);
std::unique_ptr<HirExpr> mkU32(uint32_t v, const HirSpan &sp);
std::unique_ptr<HirExpr> mkU64(uint64_t v, const HirSpan &sp);
std::unique_ptr<HirExpr> mkIntTy(const std::string &ty, int64_t v, const HirSpan &sp);
std::unique_ptr<HirExpr> mkStr(const std::string &s, const HirSpan &sp);
std::unique_ptr<HirExpr> mkBin(const std::string &op, const std::string &ty,
                               std::unique_ptr<HirExpr> l, std::unique_ptr<HirExpr> r, const HirSpan &sp);
std::unique_ptr<HirExpr> mkConv(const std::string &dst, const std::string &k,
                                std::unique_ptr<HirExpr> src, const HirSpan &sp);
std::unique_ptr<HirExpr> mkPropGet(std::unique_ptr<HirExpr> recv, const std::string &owner,
                                   const std::string &n, int32_t idx, const std::string &ty, const HirSpan &sp);
HirStmt mkPropSet(std::unique_ptr<HirExpr> recv, const std::string &owner,
                  const std::string &n, int32_t idx, const std::string &ty,
                  std::unique_ptr<HirExpr> val, const HirSpan &sp);
HirStmt mkVar(const std::string &n, const std::string &ty, bool mut,
              std::unique_ptr<HirExpr> init, const HirSpan &sp);
HirStmt mkAssign(const std::string &n, const std::string &ty,
                 std::unique_ptr<HirExpr> val, const HirSpan &sp);
HirStmt mkRet(std::unique_ptr<HirExpr> val, const HirSpan &sp);
HirStmt mkTrapBounds(const HirSpan &sp);
std::unique_ptr<HirExpr> mkByteOp(const std::string &op, const std::string &retTy,
                                  std::unique_ptr<HirExpr> recv,
                                  std::unique_ptr<HirExpr> arg, const HirSpan &sp);
HirStmt mkWr(const std::string &op, std::unique_ptr<HirExpr> arg, const HirSpan &sp);
std::unique_ptr<HirExpr> mkVecOp(const std::string &op, const std::string &ownerTy,
                                 std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp);
std::unique_ptr<HirExpr> mkMath1(const std::string &op, const std::string &retTy,
                                 std::unique_ptr<HirExpr> a, const HirSpan &sp);
std::unique_ptr<HirExpr> mkMath2(const std::string &op, const std::string &retTy,
                                 std::unique_ptr<HirExpr> a, std::unique_ptr<HirExpr> b, const HirSpan &sp);
std::unique_ptr<HirExpr> mkCall(const std::string &target, const std::string &name,
                                const std::string &retTy,
                                std::vector<std::unique_ptr<HirExpr>> args, const HirSpan &sp);

std::unique_ptr<HirExpr> mkVcDefaultValue(const std::string &ty, const HirProgram &prog,
                                          const HirSpan &sp, std::set<std::string> &visiting);
std::unique_ptr<HirExpr> mkVcFieldDefault(const HirField &f, const HirProgram &prog, const HirSpan &sp);
const HirTypeDecl *resolveVcTargetType(const HirProgram &prog,
                                       const ValueTypesModuleInfo &vtInfo,
                                       llvm::StringRef raw);

struct VcLowerer {
  HirProgram &prog;
  const ValueTypesModuleInfo &vtInfo;
  const VersionedCodecSnapshot *snap;
  std::set<std::string> &createdFns;
  std::vector<HirFunction> &synthFns;
  uint32_t &tmpSeq;
  std::vector<HirDiagnostic> &diags;
  const std::string &binReadUtf8FnId;
  int32_t &nextTypeId;

  std::string fresh(const char *pfx);
  void ensureFxVecType(llvm::StringRef name);
  std::string fieldLogicalType(const HirTypeDecl &owner, const HirField &f) const;
  VcWireKind classifyWireKind(llvm::StringRef logTy, llvm::StringRef runTy) const;
  std::string canonicalTypeSig(llvm::StringRef logTy, llvm::StringRef runTy,
                               std::set<std::string> &visiting, const HirSpan &sp);
  uint64_t computeTypeSchemaHash(const HirTypeDecl &td, llvm::StringRef skipField,
                                 std::set<std::string> &visiting, const HirSpan &sp);
  std::pair<std::string, std::string> resolveArrayElemPair(llvm::StringRef logTy, llvm::StringRef runTy) const;
  std::pair<std::string, std::string> resolveSmallVecElemPair(llvm::StringRef logTy, llvm::StringRef runTy,
                                                              uint32_t &capOut, std::string &dataArrTyOut) const;

  void emitWriteEnvelopeHeader(std::vector<HirStmt> &out, uint32_t fieldCount,
                               uint64_t schemaHash, const HirSpan &sp);
  void emitEncodePayload(std::vector<HirStmt> &out, std::unique_ptr<HirExpr> val,
                         const std::string &logTy, const std::string &runTy, const HirSpan &sp);
  void emitEncodeStructBody(std::vector<HirStmt> &body, const HirTypeDecl &td,
                            const std::string &ownerTypeId, llvm::StringRef skipField, const HirSpan &sp);
  std::string ensureEncodeFn(const HirTypeDecl &td, llvm::StringRef skipField, const HirSpan &sp);

  // Implemented in `schema-codec-versioned-decode.cpp`.
  std::unique_ptr<HirExpr> emitReadScalarAs(VcWireKind wk, const HirSpan &sp);
  std::unique_ptr<HirExpr> emitWidenedScalarRead(VcWireKind srcWk, VcWireKind dstWk,
                                                 const std::string &dstRunTy, const HirSpan &sp);
  std::unique_ptr<HirExpr> emitDecodePayloadWithWireKind(std::vector<HirStmt> &out,
                                                         VcWireKind wireKind,
                                                         const std::string &logTy,
                                                         const std::string &runTy,
                                                         const std::string &slotEndVar,
                                                         const HirSpan &sp);
  void emitElemReadDispatch(std::vector<HirStmt> &out, const std::string &arrVar,
                            const std::string &arrTy, const std::string &ewkVar,
                            const std::string &countVar, const std::string &le,
                            const std::string &re, VcWireKind expEwk, const HirSpan &sp);
  void emitCheckExactLen(std::vector<HirStmt> &out, const std::string &flenVar,
                         VcWireKind wk, const HirSpan &sp);
  void emitDecodeStructBody(std::vector<HirStmt> &body, const HirTypeDecl &td,
                            llvm::StringRef skipField, const HirSpan &sp);
  std::string ensureDecodeFn(const HirTypeDecl &td, llvm::StringRef skipField, const HirSpan &sp);
};

} // namespace tsfg::unified::vci
