// SPDX-License-Identifier: MIT
// Frame-driven stackless coroutine layout constants, cross-yield liveness analysis,
// interference-graph slot coloring, dead-RefSlot nulling, CompactObj8 overflow fallback,
// and `.tmeta 1.4.0` coroutine reflection metadata.
#pragma once

#include "../unified-hir.h"
#include <cstdint>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace tsfg::unified {

// Coroutine lifecycle states (matches `tooling/tsfgc/pkg-tmeta-coroutines.zig`).
inline constexpr uint16_t kCoroStateCreated = 0;
inline constexpr uint16_t kCoroMaxSuspendState = 65531;
inline constexpr uint16_t kCoroStateRunning = 65532;
inline constexpr uint16_t kCoroStateCancelled = 65533;
inline constexpr uint16_t kCoroStateCompleted = 65534;
inline constexpr uint16_t kCoroStateFaulted = 65535;

// Step action parameter passed to `__coro_step_<fn>(frame, input, action)`.
inline constexpr uint32_t kCoroActionResume = 0;
inline constexpr uint32_t kCoroActionCancel = 1;

// `YieldWait.kind` tags (12 B layout: kind:u8 @0, _pad[3] @1..3, argU32:u32 @4..7, argF32:f32 @8..11).
inline constexpr uint8_t kCoroWaitNextTick = 0;
inline constexpr uint8_t kCoroWaitTicks = 1;
inline constexpr uint8_t kCoroWaitFixedSec = 2;
inline constexpr uint8_t kCoroWaitSignal = 3;
inline constexpr uint8_t kCoroWaitSubCoroDone = 4;
inline constexpr uint8_t kCoroWaitTicksOrSignal = 5;

// `CoroFrameLayout.coro_flags` bits (8 B header @0..7: state:u16, wait_kind:u8, coro_flags:u8, wake_param:u32).
inline constexpr uint8_t kCoroFlagHasRefSlots = 1u << 0;
inline constexpr uint8_t kCoroFlagInFinally = 1u << 1;
inline constexpr uint8_t kCoroFlagHasSignalMask = 1u << 2;
inline constexpr uint8_t kCoroFlagWakeArmed = 1u << 3;
inline constexpr uint8_t kCoroFlagSubDone = 1u << 4;
inline constexpr uint8_t kCoroFlagArmOnly = 1u << 5;

// Reserved frame header field indices (0..3 -> 8 B header).
inline constexpr int32_t kCoroFieldState = 0;
inline constexpr int32_t kCoroFieldWaitKind = 1;
inline constexpr int32_t kCoroFieldFlags = 2;
inline constexpr int32_t kCoroFieldWakeParam = 3;
inline constexpr int32_t kCoroHeaderFieldCount = 4;

// CompactObj8 shape limits (`runtime/gen-gc.zig`: 4-bit scalar words & 4-bit ref edge slots).
inline constexpr uint32_t kCoroCompactObj8MaxRefs = 15;
inline constexpr uint32_t kCoroCompactObj8MaxValWords = 15;

// Reserved slot names matching `.tmeta 1.4.0` reflection and `coro-scheduler.zig`.
inline constexpr const char *kCoroOwnEnvSlotName = "__coro_own_env";
inline constexpr const char *kCoroSignalMaskSlotName = "__coro_signal_mask";
inline constexpr const char *kCoroExcStateSlotName = "__coro_exc_state";
inline constexpr const char *kCoroSubFramePrefix = "__coro_sub_";
inline constexpr const char *kCoroEnvRefTypeName = "ref:env";

// Default fixed-timestep tick rate used to convert `waitFixedSeconds(sec)` -> integer ticks.
inline constexpr double kCoroFixedTickHz = 60.0;

struct CoroLiveSlotMeta {
  std::string name;
  std::string type;
  uint64_t slotOffset = 8;
};

struct CoroSuspendPointMeta {
  uint16_t stateId = 0;
  std::string anchorKey;
  std::vector<CoroLiveSlotMeta> liveSlots;
};

struct CoroReflectionMeta {
  std::string fnId;
  std::string fnName;
  std::string stepFnId;
  std::string coroLayoutHash;
  bool isValueCoroutine = false;
  bool useCompactObj8 = false;
  bool hasSignalMask = false;
  bool hasOwnEnv = false;
  bool hasFinally = false;
  bool hasDelegate = false;
  uint32_t stateCount = 0;
  uint32_t refSlotCount = 0;
  uint32_t valBytes = 0;
  uint32_t valWords8b = 0;
  uint32_t frameBytes = 8;
  uint32_t frameAlign = 8;
  uint32_t signalMaskOffset = 0;
  uint32_t subFrameBytes = 0;
  uint32_t subFrameOffset = 0;
  std::string frameTypeId;
  std::string frameTypeName;
  std::vector<CoroSuspendPointMeta> suspendPoints;
};

struct CoroModuleInfo {
  std::vector<CoroReflectionMeta> coroutines;
  std::map<std::string, size_t> byFnId;
  std::map<std::string, size_t> byStepFnId;
  std::map<std::string, std::string> stepFnIdByCoroFnId;
  std::map<std::string, std::string> frameTypeIdByCoroFnId;
  std::set<std::string> coroFnIds;
  std::set<std::string> valueCoroFnIds;
  std::set<std::string> stepFnIds;
  std::set<std::string> hasFinallyCoroFnIds;
  std::string dynStepFnId;
  std::string dynTickFnId;

  bool empty() const { return coroutines.empty(); }
};

struct CoroTypeMetrics {
  uint64_t size = 8;
  uint64_t align = 8;
};

struct CoroExcEntry {
  uint32_t catchBlock = 0;
  std::string catchVar;
  std::string catchType;
};

struct CoroFinallyEntry {
  std::vector<HirStmt> stmts;
  uint32_t depth = 0;
  uint32_t outerTryId = 0;
};

struct CoroTryHandler {
  uint32_t tryId = 0;
  uint32_t outerTryId = 0;
  bool hasCatch = false;
  uint32_t catchBlock = 0;
  std::string catchVar;
  std::string catchType;
  std::vector<HirStmt> finallyStmts;
};

struct CoroCfgSwitchCase {
  std::unique_ptr<HirExpr> test;
  uint32_t targetBlock = 0;
  HirSpan span;
};

enum class CoroTermKind : uint8_t {
  None = 0,
  Goto,
  CondBr,
  SwitchBr,
  Suspend,
  Return,
  Throw,
};

struct CoroCfgBlock {
  uint32_t id = 0;
  bool isLoopHeader = false;
  std::vector<HirStmt> stmts;
  CoroTermKind term = CoroTermKind::None;
  uint32_t targetBlock = 0;
  uint32_t thenBlock = 0;
  uint32_t elseBlock = 0;
  std::unique_ptr<HirExpr> cond;
  std::unique_ptr<HirExpr> disc;
  std::vector<CoroCfgSwitchCase> switchCases;
  uint32_t defaultBlock = 0;
  // Suspend fields:
  uint16_t stateId = 0;
  bool isDelegate = false;
  std::unique_ptr<HirExpr> waitExpr;
  std::string subCoroFnId;
  std::string subSlotVar;
  std::string combinatorKind; // "all" | "race" (Form B structured concurrency)
  std::vector<std::string> combinatorSubFnIds;
  std::vector<std::unique_ptr<HirExpr>> combinatorCallExprs;
  std::string resumeVar;
  std::string resumeVarType;
  uint32_t resumeBlock = 0;
  std::string anchorKey;
  std::vector<CoroExcEntry> excChain;
  std::vector<CoroFinallyEntry> finallyChain;
  // Return / Throw fields:
  std::unique_ptr<HirExpr> valueExpr;
  HirSpan span;
};

struct CoroCfg {
  uint32_t entryBlock = 0;
  uint32_t suspendCount = 0;
  uint32_t tryCount = 0;
  bool hasTryAcrossYield = false;
  bool hasFinallyAcrossYield = false;
  bool hasDelegate = false;
  bool hasSignalMask = false;
  std::vector<CoroCfgBlock> blocks;
  std::vector<CoroTryHandler> tryHandlers;
  std::map<std::string, std::string> varTypes;
  std::map<std::string, uint64_t> subFrameSizesByState;
  std::vector<std::string> varOrder;
};

struct CoroFrameSlot {
  uint32_t slotIdx = 0;
  std::string fieldName;
  int32_t fieldIndex = 0;
  std::string type;
  bool isRef = false;
  bool isReserved = false;
  uint64_t byteOffset = 8;
  uint64_t byteSize = 8;
  uint64_t byteAlign = 8;
};

struct CoroLivenessResult {
  std::vector<CoroFrameSlot> slots;
  std::map<std::string, uint32_t> varToSlotIdx;
  std::map<std::string, int32_t> varToFieldIndex;
  std::map<uint16_t, std::string> delegateFieldByState;
  std::vector<std::vector<int32_t>> deadRefFieldIndicesAtSuspend;
  std::vector<CoroSuspendPointMeta> suspendPoints;
  uint32_t refSlotCount = 0;
  uint32_t valBytes = 0;
  uint32_t valWords8b = 0;
  uint32_t frameBytes = 8;
  uint32_t frameAlign = 8;
  bool useCompactObj8 = false;
  bool hasSignalMask = false;
  bool hasOwnEnv = false;
  bool hasExcState = false;
  int32_t ownEnvFieldIdx = -1;
  int32_t signalMaskFieldIdx = -1;
  int32_t excStateFieldIdx = -1;
  uint32_t signalMaskOffset = 0;
  uint32_t subFrameBytes = 0;
  uint32_t subFrameOffset = 0;
  std::string coroLayoutHash;
};

// Classify whether a type holds a GC-managed reference (conservative for unknown/any).
bool coroIsManagedRefType(llvm::StringRef rawType, const HirProgram &prog);

// Compute exact descending-alignment size & alignment for CoroFrameLayout val_slots.
CoroTypeMetrics coroComputeTypeMetrics(llvm::StringRef rawType, const HirProgram &prog);

// Collect variable reads and writes inside an expression or statement (excluding nested closures).
void coroCollectExprReads(const HirExpr *e, std::set<std::string> &reads);
void coroCollectStmtReadsWrites(const HirStmt &s, std::set<std::string> &reads,
                                std::set<std::string> &writes);

// Run cross-yield liveness, interference-graph slot coloring, descending-alignment packing,
// CompactObj8 vs standard managed fallback, dead RefSlot nulling, and deterministic hash.
bool computeCoroLivenessAndLayout(const HirProgram &prog,
                                    const HirFunction &fn,
                                    bool isValueCoro,
                                    const CoroCfg &cfg,
                                    const std::string &stepFnId,
                                    bool hasOwnEnv,
                                    uint64_t maxSubFrameBytes,
                                    uint64_t maxSubFrameAlign,
                                    CoroLivenessResult &out,
                                    std::string &errorOut);

} // namespace tsfg::unified
