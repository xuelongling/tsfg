// SPDX-License-Identifier: MIT
#include "coro-liveness.h"
#include "llvm/Support/JSON.h"
#include <algorithm>
#include <functional>

namespace tsfg::unified {

namespace {

uint64_t alignUp(uint64_t v, uint64_t a) {
  if (a <= 1) return v;
  const uint64_t r = v % a;
  return r == 0 ? v : v + (a - r);
}

std::string stripTypeDecorators(llvm::StringRef raw) {
  llvm::StringRef t = raw.trim();
  while (t.consume_front("ro:deep:") || t.consume_front("ro:")) {
    t = t.trim();
  }
  return t.str();
}

std::string canonicalSlotType(llvm::StringRef raw) {
  std::string s = stripTypeDecorators(raw);
  if (s.empty()) return "i64";
  return s;
}

std::string valueBucketKey(llvm::StringRef raw, const HirProgram &prog) {
  const CoroTypeMetrics m = coroComputeTypeMetrics(raw, prog);
  std::string t = canonicalSlotType(raw);
  if (m.size == 1 && m.align == 1) return "v1:" + t;
  if (m.size == 2 && m.align == 2) return "v2:" + t;
  if (m.size == 4 && m.align == 4) return "v4:" + t;
  if (m.size == 8 && m.align == 8) return "v8:" + t;
  if (m.size == 16 && m.align == 16) return "v16:" + t;
  return "vx:" + std::to_string(m.size) + "x" + std::to_string(m.align) + ":" + t;
}

void collectReadsWritesExpr(const HirExpr *e, std::set<std::string> &reads,
                            std::set<std::string> &writes, bool isWriteTarget) {
  if (!e) return;
  if (e->kind == "local") {
    if (!e->name.empty()) {
      if (isWriteTarget) writes.insert(e->name);
      else reads.insert(e->name);
    }
    return;
  }
  if (e->kind == "assign") {
    if (e->op.empty() || e->op == "=") {
      collectReadsWritesExpr(e->right.get(), reads, writes, false);
      if (e->left && e->left->kind == "local") {
        collectReadsWritesExpr(e->left.get(), reads, writes, true);
      } else {
        collectReadsWritesExpr(e->left.get(), reads, writes, false);
      }
    } else {
      collectReadsWritesExpr(e->left.get(), reads, writes, false);
      collectReadsWritesExpr(e->right.get(), reads, writes, false);
      if (e->left && e->left->kind == "local") {
        collectReadsWritesExpr(e->left.get(), reads, writes, true);
      }
    }
    return;
  }
  if (e->kind == "unary" && (e->op == "++" || e->op == "--")) {
    collectReadsWritesExpr(e->left.get(), reads, writes, false);
    if (e->left && e->left->kind == "local") {
      collectReadsWritesExpr(e->left.get(), reads, writes, true);
    }
    return;
  }
  collectReadsWritesExpr(e->left.get(), reads, writes, false);
  collectReadsWritesExpr(e->right.get(), reads, writes, false);
  collectReadsWritesExpr(e->cond.get(), reads, writes, false);
  collectReadsWritesExpr(e->thenExpr.get(), reads, writes, false);
  collectReadsWritesExpr(e->elseExpr.get(), reads, writes, false);
  collectReadsWritesExpr(e->receiver.get(), reads, writes, false);
  for (const auto &a : e->args) collectReadsWritesExpr(a.get(), reads, writes, false);
  for (const auto &p : e->props) collectReadsWritesExpr(p.value.get(), reads, writes, false);
}

CoroTypeMetrics computeMetricsInner(llvm::StringRef rawType, const HirProgram &prog,
                                    std::set<std::string> &visiting) {
  std::string s = stripTypeDecorators(rawType);
  llvm::StringRef t(s);
  if (t.empty() || t == "void" || t == "undefined" || t == "null") return {8, 8};
  if (t == "bool" || t == "boolean" || t == "i8" || t == "u8") return {1, 1};
  if (t == "i16" || t == "u16" || t == "f16") return {2, 2};
  if (t == "i32" || t == "u32" || t == "f32" || t == "fx32") return {4, 4};
  if (t == "i64" || t == "u64" || t == "f64" || t == "number" ||
      t == "isize" || t == "usize" || t == "fx64") return {8, 8};
  if (isHandleType(t)) return {8, 8};
  if (t == "Vec2f" || t == "Vec2fx") return {8, 8};
  if (t == "Vec3f" || t == "Vec3fx") return {12, 4};
  if (t == "Vec4f" || t == "Quatf") return {16, 16};
  if (t == "Mat4f") return {64, 16};
  if (t == "YieldWait") return {12, 4};
  if (t == "Pcg32" || t == "Xoroshiro128Plus") return {16, 8};
  if (isReadSpanType(t) || isMutSpanType(t) || isStringViewType(t) ||
      isScratchSpanType(t) || isByteViewType(t)) return {16, 8};

  std::string elem;
  uint32_t count = 0;
  if (parseFixedArrayType(t, elem, count)) {
    CoroTypeMetrics em = computeMetricsInner(elem, prog, visiting);
    uint64_t stride = alignUp(em.size, em.align);
    return {stride * std::max<uint32_t>(count, 1u), em.align};
  }
  if (t.starts_with("CoroStep<")) {
    return {16, 8};
  }
  if (const HirTypeDecl *td = prog.findType(t)) {
    if (td->kind == "class" || td->kind == "interface") return {8, 8};
    std::string key = !td->id.empty() ? td->id : td->name;
    if (!key.empty() && !visiting.count(key)) {
      visiting.insert(key);
      if (td->kind == "tagged_union") {
        uint64_t discSz = (td->discriminantBits == 16) ? 2 : 1;
        uint64_t maxPaySz = 0;
        uint64_t maxPayAl = 1;
        for (const auto &v : td->variants) {
          CoroTypeMetrics vm = computeMetricsInner(v.type, prog, visiting);
          maxPaySz = std::max(maxPaySz, vm.size);
          maxPayAl = std::max(maxPayAl, vm.align);
        }
        visiting.erase(key);
        uint64_t maxAl = std::max(discSz, maxPayAl);
        uint64_t payOff = alignUp(discSz, maxPayAl);
        return {alignUp(payOff + maxPaySz, maxAl), maxAl};
      }
      uint64_t cursor = 0;
      uint64_t maxAlign = 1;
      for (const auto &f : td->fields) {
        if (f.isStatic) continue;
        CoroTypeMetrics fm = computeMetricsInner(f.type, prog, visiting);
        cursor = alignUp(cursor, fm.align);
        cursor += fm.size;
        maxAlign = std::max(maxAlign, fm.align);
      }
      visiting.erase(key);
      return {cursor == 0 ? 8 : alignUp(cursor, maxAlign), maxAlign};
    }
  }
  return {8, 8};
}

bool isManagedRefInner(llvm::StringRef rawType, const HirProgram &prog,
                       std::set<std::string> &visiting) {
  std::string s = stripTypeDecorators(rawType);
  llvm::StringRef t(s);
  if (t.empty() || t == "any" || t == "unknown" || t == "object" || t == "string") return true;
  if (t == kCoroEnvRefTypeName) return true;
  if (t == "void" || t == "undefined" || t == "null" || t == "never") return false;
  if (isScalarType(t) || t == "fx32" || t == "fx64") return false;
  if (isHandleType(t) || isVecMathType(t) || t == "Vec2fx" || t == "Vec3fx") return false;
  if (t == "YieldWait" || t == "Pcg32" || t == "Xoroshiro128Plus") return false;
  if (t == "true" || t == "false") return false;
  if (isUnionType(t)) {
    int depth = 0;
    size_t start = 0;
    for (size_t i = 0; i <= t.size(); ++i) {
      if (i < t.size()) {
        char c = t[i];
        if (c == '<' || c == '(' || c == '[') ++depth;
        else if (c == '>') {
          if (!(i > 0 && t[i - 1] == '-')) --depth;
        } else if (c == ')' || c == ']') --depth;
        else if (c == '|' && depth == 0) {
          if (isManagedRefInner(t.slice(start, i), prog, visiting)) return true;
          start = i + 1;
        }
      } else {
        if (isManagedRefInner(t.slice(start, i), prog, visiting)) return true;
      }
    }
    return false;
  }
  if (isArrayType(t) || isMapType(t) || isSetType(t) || isFunctionType(t) ||
      t.starts_with("Coroutine<") || t.starts_with("ReadSpan<") || t.starts_with("Span<") ||
      t == "ByteReader" || t == "ByteWriter" || t == "StringView") {
    return true;
  }
  std::string elem;
  uint32_t count = 0;
  if (parseFixedArrayType(t, elem, count)) {
    return isManagedRefInner(elem, prog, visiting);
  }
  if (t.starts_with("CoroStep<")) {
    llvm::StringRef inner = t.slice(9, t.size() - 1);
    int depth = 0;
    for (size_t i = 0; i < inner.size(); ++i) {
      char c = inner[i];
      if (c == '<' || c == '(' || c == '[') ++depth;
      else if (c == '>' || c == ')' || c == ']') --depth;
      else if (c == ',' && depth == 0) {
        return isManagedRefInner(inner.slice(0, i), prog, visiting) ||
               isManagedRefInner(inner.drop_front(i + 1), prog, visiting);
      }
    }
    return true;
  }
  if (const HirTypeDecl *td = prog.findType(t)) {
    if (td->kind == "class" || td->kind == "interface") return true;
    std::string key = !td->id.empty() ? td->id : td->name;
    if (!key.empty() && !visiting.count(key)) {
      visiting.insert(key);
      if (td->kind == "tagged_union") {
        for (const auto &v : td->variants) {
          if (isManagedRefInner(v.type, prog, visiting)) {
            visiting.erase(key);
            return true;
          }
        }
        visiting.erase(key);
        return false;
      }
      for (const auto &f : td->fields) {
        if (f.isStatic) continue;
        if (isManagedRefInner(f.type, prog, visiting)) {
          visiting.erase(key);
          return true;
        }
      }
      visiting.erase(key);
      return false;
    }
    return false;
  }
  // Numeric literal types (e.g. "0", "1", "3.14") are pure values.
  bool numOk = !t.empty();
  size_t idx = (t[0] == '-' || t[0] == '+') ? 1 : 0;
  bool sawDigit = false, sawDot = false;
  for (; idx < t.size(); ++idx) {
    char c = t[idx];
    if (c >= '0' && c <= '9') sawDigit = true;
    else if (c == '.' && !sawDot) sawDot = true;
    else { numOk = false; break; }
  }
  if (numOk && sawDigit) return false;
  return true;
}

} // namespace

bool coroIsManagedRefType(llvm::StringRef rawType, const HirProgram &prog) {
  std::set<std::string> visiting;
  return isManagedRefInner(rawType, prog, visiting);
}

CoroTypeMetrics coroComputeTypeMetrics(llvm::StringRef rawType, const HirProgram &prog) {
  std::set<std::string> visiting;
  return computeMetricsInner(rawType, prog, visiting);
}

void coroCollectExprReads(const HirExpr *e, std::set<std::string> &reads) {
  std::set<std::string> unusedWrites;
  collectReadsWritesExpr(e, reads, unusedWrites, false);
}

void coroCollectStmtReadsWrites(const HirStmt &s, std::set<std::string> &reads,
                                std::set<std::string> &writes) {
  if (s.kind == "var") {
    collectReadsWritesExpr(s.expr.get(), reads, writes, false);
    if (!s.name.empty()) writes.insert(s.name);
    return;
  }
  if (s.kind == "expr" || s.kind == "return" || s.kind == "throw") {
    collectReadsWritesExpr(s.expr.get(), reads, writes, false);
    return;
  }
  if (s.kind == "coro_yield") {
    collectReadsWritesExpr(s.expr.get(), reads, writes, false);
    if (!s.name.empty()) writes.insert(s.name);
    return;
  }
  if (s.kind == "coro_cond_br") {
    collectReadsWritesExpr(s.cond.get(), reads, writes, false);
    return;
  }
  if (s.kind == "coro_set_exc_state" || s.kind == "coro_label" || s.kind == "coro_goto" ||
      s.kind == "coro_trap" || s.kind == "coro_clone_env") {
    return;
  }
  if (s.kind == "coro_dispatch" || s.kind == "switch") {
    collectReadsWritesExpr(s.expr.get(), reads, writes, false);
    for (const auto &c : s.cases) {
      collectReadsWritesExpr(c.test.get(), reads, writes, false);
      for (const auto &bs : c.body) coroCollectStmtReadsWrites(bs, reads, writes);
    }
    return;
  }
  collectReadsWritesExpr(s.expr.get(), reads, writes, false);
  if (s.init) coroCollectStmtReadsWrites(*s.init, reads, writes);
  collectReadsWritesExpr(s.cond.get(), reads, writes, false);
  collectReadsWritesExpr(s.update.get(), reads, writes, false);
  for (const auto &ts : s.thenStmts) coroCollectStmtReadsWrites(ts, reads, writes);
  for (const auto &es : s.elseStmts) coroCollectStmtReadsWrites(es, reads, writes);
  for (const auto &bs : s.body) coroCollectStmtReadsWrites(bs, reads, writes);
  for (const auto &cs : s.catchBody) coroCollectStmtReadsWrites(cs, reads, writes);
  for (const auto &fs : s.finallyBody) coroCollectStmtReadsWrites(fs, reads, writes);
}

bool computeCoroLivenessAndLayout(const HirProgram &prog,
                                    const HirFunction &fn,
                                    bool isValueCoro,
                                    const CoroCfg &cfg,
                                    const std::string &stepFnId,
                                    bool hasOwnEnv,
                                    uint64_t maxSubFrameBytes,
                                    uint64_t maxSubFrameAlign,
                                    CoroLivenessResult &out,
                                    std::string &errorOut) {
  out = CoroLivenessResult{};
  out.hasSignalMask = cfg.hasSignalMask;
  out.hasOwnEnv = hasOwnEnv && !isValueCoro;
  out.hasExcState = cfg.hasTryAcrossYield && !isValueCoro;

  const size_t numBlocks = cfg.blocks.size();
  std::vector<std::set<std::string>> useSet(numBlocks), defSet(numBlocks);
  std::vector<std::vector<uint32_t>> succs(numBlocks);

  // Collect per-block GEN/KILL sets and successor edges (including resume/finally/catch edges).
  for (size_t bi = 0; bi < numBlocks; ++bi) {
    const auto &blk = cfg.blocks[bi];
    std::set<std::string> blkDef;
    for (const auto &st : blk.stmts) {
      std::set<std::string> r, w;
      coroCollectStmtReadsWrites(st, r, w);
      for (const auto &v : r) {
        if (!blkDef.count(v)) useSet[bi].insert(v);
      }
      for (const auto &v : w) {
        blkDef.insert(v);
        defSet[bi].insert(v);
      }
    }
    auto addTermReads = [&](const HirExpr *e) {
      std::set<std::string> r;
      coroCollectExprReads(e, r);
      for (const auto &v : r) {
        if (!blkDef.count(v)) useSet[bi].insert(v);
      }
    };
    switch (blk.term) {
    case CoroTermKind::Goto:
      succs[bi].push_back(blk.targetBlock);
      break;
    case CoroTermKind::CondBr:
      addTermReads(blk.cond.get());
      succs[bi].push_back(blk.thenBlock);
      succs[bi].push_back(blk.elseBlock);
      break;
    case CoroTermKind::SwitchBr:
      addTermReads(blk.disc.get());
      for (const auto &c : blk.switchCases) {
        addTermReads(c.test.get());
        succs[bi].push_back(c.targetBlock);
      }
      succs[bi].push_back(blk.defaultBlock);
      break;
    case CoroTermKind::Suspend: {
      addTermReads(blk.waitExpr.get());
      if (!blk.resumeVar.empty()) defSet[bi].insert(blk.resumeVar);
      succs[bi].push_back(blk.resumeBlock);
      // Variables read by enclosing `finally` or `catch` chains must stay alive at suspend point!
      for (const auto &fe : blk.finallyChain) {
        for (const auto &fs : fe.stmts) {
          std::set<std::string> r, w;
          coroCollectStmtReadsWrites(fs, r, w);
          for (const auto &v : r) {
            if (!blkDef.count(v)) useSet[bi].insert(v);
          }
        }
      }
      break;
    }
    case CoroTermKind::Return:
    case CoroTermKind::Throw:
      addTermReads(blk.valueExpr.get());
      for (const auto &fe : blk.finallyChain) {
        for (const auto &fs : fe.stmts) {
          std::set<std::string> r, w;
          coroCollectStmtReadsWrites(fs, r, w);
          for (const auto &v : r) {
            if (!blkDef.count(v)) useSet[bi].insert(v);
          }
        }
      }
      break;
    case CoroTermKind::None:
      break;
    }
    for (const auto &ce : blk.excChain) {
      if (ce.catchBlock < numBlocks) succs[bi].push_back(ce.catchBlock);
    }
  }

  // Standard iterative backward dataflow liveness over CoroCfg.
  std::vector<std::set<std::string>> liveIn(numBlocks), liveOut(numBlocks);
  bool changed = true;
  while (changed) {
    changed = false;
    for (size_t bi = numBlocks; bi-- > 0;) {
      std::set<std::string> newOut;
      for (uint32_t s : succs[bi]) {
        if (s >= numBlocks) continue;
        newOut.insert(liveIn[s].begin(), liveIn[s].end());
      }
      std::set<std::string> newIn = useSet[bi];
      for (const auto &v : newOut) {
        if (!defSet[bi].count(v)) newIn.insert(v);
      }
      if (newOut != liveOut[bi] || newIn != liveIn[bi]) {
        liveOut[bi] = std::move(newOut);
        liveIn[bi] = std::move(newIn);
        changed = true;
      }
    }
  }

  // Determine exact cross-yield live set per suspend point `k` (`1..K`).
  std::set<std::string> paramNames;
  for (const auto &p : fn.params) {
    if (!p.captured) paramNames.insert(p.name);
  }

  std::set<std::string> persistVars;
  std::map<uint16_t, std::set<std::string>> liveVarsAtState;
  std::vector<const CoroCfgBlock *> suspendBlocks;
  for (const auto &blk : cfg.blocks) {
    if (blk.term != CoroTermKind::Suspend) continue;
    suspendBlocks.push_back(&blk);
    auto &ls = liveVarsAtState[blk.stateId];
    if (blk.resumeBlock < numBlocks) {
      for (const auto &v : liveIn[blk.resumeBlock]) {
        if (!cfg.varTypes.count(v) && !paramNames.count(v)) continue;
        persistVars.insert(v);
        if (v != blk.resumeVar) {
          ls.insert(v);
        }
      }
    }
    for (const auto &fe : blk.finallyChain) {
      for (const auto &fs : fe.stmts) {
        std::set<std::string> r, w;
        coroCollectStmtReadsWrites(fs, r, w);
        for (const auto &v : r) {
          if (!cfg.varTypes.count(v) && !paramNames.count(v)) continue;
          ls.insert(v);
          persistVars.insert(v);
        }
      }
    }
    for (const auto &ce : blk.excChain) {
      if (ce.catchBlock >= numBlocks) continue;
      for (const auto &v : liveIn[ce.catchBlock]) {
        if (v == ce.catchVar) continue;
        if (!cfg.varTypes.count(v) && !paramNames.count(v)) continue;
        ls.insert(v);
        persistVars.insert(v);
      }
    }
  }
  // Persist catch variables referenced inside catch blocks of try/catch across yield.
  for (const auto &th : cfg.tryHandlers) {
    if (th.hasCatch && !th.catchVar.empty() && th.catchBlock < numBlocks &&
        liveIn[th.catchBlock].count(th.catchVar)) {
      persistVars.insert(th.catchVar);
    }
  }
  // Parameters used anywhere in the body must persist from factory construction (`state = 0`).
  for (const auto &p : fn.params) {
    if (p.captured) continue;
    if (liveIn[cfg.entryBlock].count(p.name) || useSet[cfg.entryBlock].count(p.name)) {
      persistVars.insert(p.name);
    }
  }
  // Check any suspend block's live vars: include parameters read after any suspend.
  for (const auto &kv : liveVarsAtState) {
    for (const auto &v : kv.second) {
      if (paramNames.count(v)) persistVars.insert(v);
    }
  }
  // Also preserve parameters read inside any block reachable from entryBlock (factory does zero execution).
  for (size_t bi = 0; bi < numBlocks; ++bi) {
    for (const auto &v : useSet[bi]) {
      if (paramNames.count(v)) persistVars.insert(v);
    }
  }

  // Classify persistent variables into ref vs value interference coloring buckets.
  auto varTypeOf = [&](const std::string &v) -> std::string {
    auto it = cfg.varTypes.find(v);
    if (it != cfg.varTypes.end() && !it->second.empty()) return canonicalSlotType(it->second);
    for (const auto &p : fn.params) {
      if (p.name == v && !p.type.empty()) return canonicalSlotType(p.type);
    }
    return "i64";
  };

  std::vector<std::string> sortedVars(persistVars.begin(), persistVars.end());
  std::sort(sortedVars.begin(), sortedVars.end());

  std::map<std::string, std::string> bucketOfVar;
  std::map<std::string, bool> isRefVar;
  std::map<std::string, std::set<std::string>> interfere;

  for (const auto &v : sortedVars) {
    std::string ty = varTypeOf(v);
    bool isRef = coroIsManagedRefType(ty, prog);
    if (isValueCoro && isRef) {
      errorOut = "[r03-coro-value-ref-slot] @coroutine @component '" + fn.name +
                 "' cannot persist managed reference variable '" + v + "' of type '" + ty + "'";
      return false;
    }
    isRefVar[v] = isRef;
    bucketOfVar[v] = isRef ? "ref" : valueBucketKey(ty, prog);
  }

  // Build interference edges:
  // 1) Variables simultaneously live at the same suspend point.
  // 2) All persistent parameters (simultaneously live at state 0 when factory returns).
  // 3) Full backward intra-block live-range interference (plus suspend resumeVar write edge & catchVar entry edge).
  auto addInterfere = [&](const std::string &a, const std::string &b) {
    if (a == b) return;
    auto ia = bucketOfVar.find(a);
    auto ib = bucketOfVar.find(b);
    if (ia == bucketOfVar.end() || ib == bucketOfVar.end() || ia->second != ib->second) return;
    interfere[a].insert(b);
    interfere[b].insert(a);
  };
  for (const auto &kv : liveVarsAtState) {
    std::vector<std::string> lv(kv.second.begin(), kv.second.end());
    for (size_t i = 0; i < lv.size(); ++i) {
      for (size_t j = i + 1; j < lv.size(); ++j) {
        addInterfere(lv[i], lv[j]);
      }
    }
  }
  std::vector<std::string> persistParams;
  for (const auto &v : sortedVars) {
    if (paramNames.count(v)) persistParams.push_back(v);
  }
  for (size_t i = 0; i < persistParams.size(); ++i) {
    for (size_t j = i + 1; j < persistParams.size(); ++j) {
      addInterfere(persistParams[i], persistParams[j]);
    }
  }
  for (const auto &th : cfg.tryHandlers) {
    if (th.hasCatch && !th.catchVar.empty() && th.catchBlock < numBlocks) {
      for (const auto &v : liveIn[th.catchBlock]) addInterfere(th.catchVar, v);
    }
  }
  for (size_t bi = 0; bi < numBlocks; ++bi) {
    const auto &blk = cfg.blocks[bi];
    std::set<std::string> curLive = liveOut[bi];
    auto addExprLive = [&](const HirExpr *e) {
      std::set<std::string> r;
      coroCollectExprReads(e, r);
      curLive.insert(r.begin(), r.end());
    };
    auto addFinLive = [&]() {
      for (const auto &fe : blk.finallyChain) {
        for (const auto &fs : fe.stmts) {
          std::set<std::string> r, w;
          coroCollectStmtReadsWrites(fs, r, w);
          curLive.insert(r.begin(), r.end());
        }
      }
    };
    switch (blk.term) {
    case CoroTermKind::Suspend:
      if (!blk.resumeVar.empty() && blk.resumeBlock < numBlocks) {
        for (const auto &v : liveIn[blk.resumeBlock]) addInterfere(blk.resumeVar, v);
        for (const auto &ce : blk.excChain) {
          if (ce.catchBlock >= numBlocks) continue;
          for (const auto &v : liveIn[ce.catchBlock]) {
            if (v != ce.catchVar) addInterfere(blk.resumeVar, v);
          }
        }
        curLive.erase(blk.resumeVar);
      }
      addFinLive();
      for (const auto &ce : blk.excChain) {
        if (ce.catchBlock >= numBlocks) continue;
        for (const auto &v : liveIn[ce.catchBlock]) {
          if (v != ce.catchVar) curLive.insert(v);
        }
      }
      addExprLive(blk.waitExpr.get());
      break;
    case CoroTermKind::CondBr:
      addExprLive(blk.cond.get());
      break;
    case CoroTermKind::SwitchBr:
      addExprLive(blk.disc.get());
      for (const auto &c : blk.switchCases) addExprLive(c.test.get());
      break;
    case CoroTermKind::Return:
    case CoroTermKind::Throw:
      addFinLive();
      addExprLive(blk.valueExpr.get());
      break;
    default:
      break;
    }
    for (size_t si = blk.stmts.size(); si-- > 0;) {
      const auto &st = blk.stmts[si];
      std::set<std::string> r, w;
      coroCollectStmtReadsWrites(st, r, w);
      const bool compoundStmt = (st.kind != "var" && st.kind != "expr");
      for (const auto &defV : w) {
        for (const auto &lvV : curLive) addInterfere(defV, lvV);
        if (compoundStmt) {
          for (const auto &rv : r) addInterfere(defV, rv);
          for (const auto &wv : w) addInterfere(defV, wv);
        }
      }
      for (const auto &defV : w) curLive.erase(defV);
      curLive.insert(r.begin(), r.end());
    }
  }

  // Greedy deterministic slot coloring per bucket.
  struct ColorSlot {
    std::string bucket;
    std::string type;
    bool isRef = false;
    std::vector<std::string> members;
  };
  std::vector<ColorSlot> colorSlots;
  std::map<std::string, uint32_t> varToColor;

  for (const auto &v : sortedVars) {
    const std::string &bkt = bucketOfVar[v];
    uint32_t chosen = UINT32_MAX;
    for (uint32_t si = 0; si < static_cast<uint32_t>(colorSlots.size()); ++si) {
      if (colorSlots[si].bucket != bkt) continue;
      bool conflict = false;
      for (const auto &m : colorSlots[si].members) {
        if (interfere[v].count(m)) {
          conflict = true;
          break;
        }
      }
      if (!conflict) {
        chosen = si;
        break;
      }
    }
    if (chosen == UINT32_MAX) {
      chosen = static_cast<uint32_t>(colorSlots.size());
      colorSlots.push_back({bkt, varTypeOf(v), isRefVar[v], {}});
    }
    colorSlots[chosen].members.push_back(v);
    varToColor[v] = chosen;
  }

  // Reserve Form A special ref slots FIRST (`__coro_own_env` at ref_slots[0], plus delegate slots).
  std::vector<CoroFrameSlot> refSlots;
  std::vector<CoroFrameSlot> valSlots;

  if (out.hasOwnEnv) {
    CoroFrameSlot envSlot;
    envSlot.fieldName = kCoroOwnEnvSlotName;
    envSlot.type = kCoroEnvRefTypeName;
    envSlot.isRef = true;
    envSlot.isReserved = true;
    envSlot.byteSize = 8;
    envSlot.byteAlign = 8;
    refSlots.push_back(std::move(envSlot));
  }

  // Form A delegate sub-coroutine ref slots (one reusable slot per non-overlapping delegate state).
  if (cfg.hasDelegate && !isValueCoro) {
    CoroFrameSlot subSlot;
    subSlot.fieldName = std::string(kCoroSubFramePrefix) + "0";
    subSlot.type = "Coroutine<YieldWait,void,void>";
    subSlot.isRef = true;
    subSlot.isReserved = true;
    subSlot.byteSize = 8;
    subSlot.byteAlign = 8;
    refSlots.push_back(std::move(subSlot));
    for (const auto *blk : suspendBlocks) {
      if (blk->isDelegate) {
        out.delegateFieldByState[blk->stateId] = std::string(kCoroSubFramePrefix) + "0";
      }
    }
  }

  // Append colored ref and val slots.
  std::map<uint32_t, uint32_t> colorToFinalSlotIdx;
  uint32_t refSeq = 0;
  uint32_t valSeq = 0;
  for (uint32_t ci = 0; ci < static_cast<uint32_t>(colorSlots.size()); ++ci) {
    const auto &cs = colorSlots[ci];
    CoroFrameSlot fs;
    fs.type = cs.type;
    fs.isRef = cs.isRef;
    fs.isReserved = false;
    if (cs.isRef) {
      fs.fieldName = "__coro_ref_" + std::to_string(refSeq++);
      fs.byteSize = 8;
      fs.byteAlign = 8;
      colorToFinalSlotIdx[ci] = static_cast<uint32_t>(refSlots.size());
      refSlots.push_back(std::move(fs));
    } else {
      CoroTypeMetrics tm = coroComputeTypeMetrics(cs.type, prog);
      fs.fieldName = "__coro_val_" + std::to_string(valSeq++);
      fs.byteSize = tm.size;
      fs.byteAlign = tm.align;
      colorToFinalSlotIdx[ci] = 0x80000000u | static_cast<uint32_t>(valSlots.size());
      valSlots.push_back(std::move(fs));
    }
  }

  if (out.hasSignalMask) {
    CoroFrameSlot sm;
    sm.fieldName = kCoroSignalMaskSlotName;
    sm.type = "u32";
    sm.isRef = false;
    sm.isReserved = true;
    sm.byteSize = 4;
    sm.byteAlign = 4;
    valSlots.push_back(std::move(sm));
  }
  if (out.hasExcState) {
    CoroFrameSlot es;
    es.fieldName = kCoroExcStateSlotName;
    es.type = "i32";
    es.isRef = false;
    es.isReserved = true;
    es.byteSize = 4;
    es.byteAlign = 4;
    valSlots.push_back(std::move(es));
  }

  // Pack `ref_slots[R]` strictly at offset `8 .. 8 + 8*R - 1`.
  uint64_t cursor = 8;
  uint64_t maxAlign = 8;
  int32_t nextFieldIdx = kCoroHeaderFieldCount;
  std::map<uint32_t, uint32_t> origValPosToFinalIdx;

  for (size_t ri = 0; ri < refSlots.size(); ++ri) {
    refSlots[ri].slotIdx = static_cast<uint32_t>(out.slots.size());
    refSlots[ri].fieldIndex = nextFieldIdx++;
    refSlots[ri].byteOffset = cursor;
    cursor += 8;
    if (refSlots[ri].fieldName == kCoroOwnEnvSlotName) out.ownEnvFieldIdx = refSlots[ri].fieldIndex;
    out.slots.push_back(refSlots[ri]);
  }
  out.refSlotCount = static_cast<uint32_t>(refSlots.size());

  // Sort `val_slots` by descending alignment (16 -> 8 -> 4 -> 2 -> 1), tie-broken deterministically by name.
  std::vector<size_t> valOrder(valSlots.size());
  for (size_t i = 0; i < valSlots.size(); ++i) valOrder[i] = i;
  std::stable_sort(valOrder.begin(), valOrder.end(), [&](size_t a, size_t b) {
    if (valSlots[a].byteAlign != valSlots[b].byteAlign) return valSlots[a].byteAlign > valSlots[b].byteAlign;
    if (valSlots[a].byteSize != valSlots[b].byteSize) return valSlots[a].byteSize > valSlots[b].byteSize;
    return valSlots[a].fieldName < valSlots[b].fieldName;
  });

  const uint64_t valStart = cursor;
  for (size_t idxInSorted = 0; idxInSorted < valOrder.size(); ++idxInSorted) {
    size_t origIdx = valOrder[idxInSorted];
    CoroFrameSlot &vs = valSlots[origIdx];
    cursor = alignUp(cursor, vs.byteAlign);
    vs.byteOffset = cursor;
    vs.slotIdx = static_cast<uint32_t>(out.slots.size());
    vs.fieldIndex = nextFieldIdx++;
    cursor += vs.byteSize;
    maxAlign = std::max(maxAlign, vs.byteAlign);
    if (vs.fieldName == kCoroSignalMaskSlotName) {
      out.signalMaskFieldIdx = vs.fieldIndex;
      out.signalMaskOffset = static_cast<uint32_t>(vs.byteOffset);
    }
    if (vs.fieldName == kCoroExcStateSlotName) {
      out.excStateFieldIdx = vs.fieldIndex;
    }
    origValPosToFinalIdx[static_cast<uint32_t>(origIdx)] = vs.slotIdx;
    out.slots.push_back(vs);
  }

  // Form B union subframe region for non-overlapping DAG `yield*` delegation.
  if (isValueCoro && cfg.hasDelegate && maxSubFrameBytes > 0) {
    uint64_t subAlign = std::max<uint64_t>(maxSubFrameAlign, 8);
    cursor = alignUp(cursor, subAlign);
    out.subFrameOffset = static_cast<uint32_t>(cursor);
    out.subFrameBytes = static_cast<uint32_t>(maxSubFrameBytes);
    cursor += maxSubFrameBytes;
    maxAlign = std::max(maxAlign, subAlign);
  }

  out.frameAlign = static_cast<uint32_t>(maxAlign);
  out.frameBytes = static_cast<uint32_t>(alignUp(cursor, maxAlign));
  out.valBytes = static_cast<uint32_t>(out.frameBytes - valStart);
  out.valWords8b = (out.valBytes + 7u) / 8u;
  out.useCompactObj8 = !isValueCoro &&
                       (out.refSlotCount <= kCoroCompactObj8MaxRefs) &&
                       (out.valWords8b <= kCoroCompactObj8MaxValWords);

  // Map variables -> final slot indices & field indices.
  for (const auto &v : sortedVars) {
    uint32_t ci = varToColor[v];
    uint32_t encoded = colorToFinalSlotIdx[ci];
    uint32_t finalSlot = (encoded & 0x80000000u)
                             ? origValPosToFinalIdx[encoded & 0x7FFFFFFFu]
                             : encoded;
    out.varToSlotIdx[v] = finalSlot;
    out.varToFieldIndex[v] = out.slots[finalSlot].fieldIndex;
  }

  // Build dead RefSlot nulling sets & `.tmeta 1.4.0` `suspendPoints[]` sorted by `stateId`.
  std::sort(suspendBlocks.begin(), suspendBlocks.end(),
            [](const CoroCfgBlock *a, const CoroCfgBlock *b) { return a->stateId < b->stateId; });
  out.deadRefFieldIndicesAtSuspend.resize(cfg.suspendCount + 1);

  for (const auto *blk : suspendBlocks) {
    std::set<uint32_t> liveRefSlotSet;
    if (out.hasOwnEnv) liveRefSlotSet.insert(0u);
    if (blk->isDelegate && !isValueCoro) {
      for (const auto &sl : out.slots) {
        if (sl.fieldName == std::string(kCoroSubFramePrefix) + "0") {
          liveRefSlotSet.insert(sl.slotIdx);
          break;
        }
      }
    }

    CoroSuspendPointMeta spMeta;
    spMeta.stateId = blk->stateId;
    spMeta.anchorKey = blk->anchorKey;

    std::set<std::string> emittedNames;
    if (out.hasSignalMask) {
      spMeta.liveSlots.push_back({kCoroSignalMaskSlotName, "u32", out.signalMaskOffset});
      emittedNames.insert(kCoroSignalMaskSlotName);
    }
    if (out.hasOwnEnv) {
      spMeta.liveSlots.push_back({kCoroOwnEnvSlotName, kCoroEnvRefTypeName, 8});
      emittedNames.insert(kCoroOwnEnvSlotName);
    }
    auto lsIt = liveVarsAtState.find(blk->stateId);
    if (lsIt != liveVarsAtState.end()) {
      for (const auto &v : lsIt->second) {
        auto sit = out.varToSlotIdx.find(v);
        if (sit == out.varToSlotIdx.end()) continue;
        const auto &sl = out.slots[sit->second];
        if (sl.isRef) liveRefSlotSet.insert(sl.slotIdx);
        if (emittedNames.insert(v).second) {
          spMeta.liveSlots.push_back({v, varTypeOf(v), sl.byteOffset});
        }
      }
    }
    if (blk->isDelegate && !isValueCoro) {
      auto dit = out.delegateFieldByState.find(blk->stateId);
      if (dit != out.delegateFieldByState.end()) {
        for (const auto &sl : out.slots) {
          if (sl.fieldName == dit->second && emittedNames.insert(dit->second).second) {
            spMeta.liveSlots.push_back({dit->second, sl.type, sl.byteOffset});
            break;
          }
        }
      }
    }
    std::sort(spMeta.liveSlots.begin(), spMeta.liveSlots.end(),
              [](const CoroLiveSlotMeta &a, const CoroLiveSlotMeta &b) {
                if (a.slotOffset != b.slotOffset) return a.slotOffset < b.slotOffset;
                return a.name < b.name;
              });
    out.suspendPoints.push_back(std::move(spMeta));

    for (const auto &sl : out.slots) {
      if (sl.isRef && !liveRefSlotSet.count(sl.slotIdx)) {
        out.deadRefFieldIndicesAtSuspend[blk->stateId].push_back(sl.fieldIndex);
      }
    }
  }

  // Compute deterministic SHA-256 `coroLayoutHash` over frame geometry + slots + suspend points.
  llvm::json::Array slotArr;
  for (const auto &sl : out.slots) {
    slotArr.push_back(llvm::json::Object{
        {"align", static_cast<int64_t>(sl.byteAlign)},
        {"isRef", sl.isRef},
        {"name", sl.fieldName},
        {"offset", static_cast<int64_t>(sl.byteOffset)},
        {"size", static_cast<int64_t>(sl.byteSize)},
        {"type", sl.type},
    });
  }
  llvm::json::Array spArr;
  for (const auto &sp : out.suspendPoints) {
    llvm::json::Array lsArr;
    for (const auto &ls : sp.liveSlots) {
      lsArr.push_back(llvm::json::Object{
          {"name", ls.name},
          {"slotOffset", static_cast<int64_t>(ls.slotOffset)},
          {"type", ls.type},
      });
    }
    spArr.push_back(llvm::json::Object{
        {"anchorKey", sp.anchorKey},
        {"liveSlots", std::move(lsArr)},
        {"stateId", static_cast<int64_t>(sp.stateId)},
    });
  }
  llvm::json::Value basis = llvm::json::Object{
      {"frameAlign", static_cast<int64_t>(out.frameAlign)},
      {"frameBytes", static_cast<int64_t>(out.frameBytes)},
      {"isValueCoroutine", isValueCoro},
      {"refSlotCount", static_cast<int64_t>(out.refSlotCount)},
      {"slots", std::move(slotArr)},
      {"stepFnId", stepFnId},
      {"subFrameBytes", static_cast<int64_t>(out.subFrameBytes)},
      {"suspendPoints", std::move(spArr)},
      {"valBytes", static_cast<int64_t>(out.valBytes)},
  };
  out.coroLayoutHash = sha256Prefixed(canonicalJson(basis));
  return true;
}

} // namespace tsfg::unified
