// SPDX-License-Identifier: MIT
// Wave 2 ECS v3 metadata verification, @stage topological sorting (`r10-system-cycle`),
// Res/ResMut & Lookup borrow exclusivity validation, Pair/Observer/Hierarchy descriptors,
// and `.tmeta` sidecar schedule metadata emission.
#pragma once

#include "../unified-hir.h"
#include "../unified-verify.h"
#include "llvm/Support/JSON.h"
#include <cstdint>
#include <map>
#include <string>
#include <vector>

namespace tsfg::unified {

// Match runtime constants locked in `runtime/ecs/stage-scheduler.zig` & `relations-hierarchy.zig`.
inline constexpr uint32_t kEcsV3RelChildOf = 1u;
inline constexpr uint32_t kEcsV3RelPrefabOf = 2u;
inline constexpr uint32_t kEcsV3FirstCustomRelId = 16u;

inline constexpr uint32_t kEcsV3StagePreUpdate = 0u;
inline constexpr uint32_t kEcsV3StageFixedUpdate = 1u;
inline constexpr uint32_t kEcsV3StageUpdate = 2u;
inline constexpr uint32_t kEcsV3StagePostUpdate = 3u;
inline constexpr uint32_t kEcsV3StageExportRender = 4u;

struct EcsV3PairMeta {
  std::string relation;
  uint32_t relationId = 0;
  std::string target;
  std::string targetId;
};

struct EcsV3SystemMeta {
  std::string fnId;
  std::string name;
  std::string stage;
  uint32_t stageIndex = kEcsV3StageUpdate;
  uint32_t orderIndex = 0;
  std::vector<std::string> before;
  std::vector<std::string> after;
  std::string onAdd;
  std::string onRemove;
  std::string hierarchyRelation;
  uint32_t hierarchyRelationId = 0;
  std::vector<EcsV3PairMeta> pairs;
  std::vector<std::string> lookupReads;
  std::vector<std::string> lookupWrites;
  std::vector<std::string> eventReaders;
  std::vector<std::string> eventWriters;
  std::vector<std::string> resReads;
  std::vector<std::string> resWrites;
  bool rollbackSafe = false;
  bool isObserver = false;
  bool isHierarchyPropagate = false;
};

struct EcsV3ObserverMeta {
  std::string kind; // "on_add" | "on_remove"
  std::string component;
  std::string componentId;
  std::string fnId;
  std::string fnName;
};

struct EcsV3ModuleInfo {
  std::vector<EcsV3SystemMeta> systems;
  std::map<std::string, size_t> systemIndexByFnId;
  std::vector<std::string> stageOrder[5]; // Ordered system functionIds per stage 0..4
  std::vector<EcsV3ObserverMeta> observers;
  std::map<std::string, uint32_t> relationIds;

  bool empty() const { return systems.empty() && observers.empty(); }
};

// Fast check so non-ECS-v3 modules skip all ECS v3 passes completely.
bool programHasEcsV3(const HirProgram &prog);

// Validate ECS v3 metadata, intra-system Res/Lookup exclusivity, event payload value-safety,
// Pair/Observer/Hierarchy types, and @stage ordering (`r10-system-cycle`).
// Returns true on success and populates `outInfo`.
bool verifyAndLowerEcsV3(HirProgram &prog, VerifiedEffects &effects,
                         EcsV3ModuleInfo &outInfo,
                         std::vector<HirDiagnostic> &diags);

// Emit optional top-level `ecsSchedule` JSON object for `.tmeta` sidecar.
llvm::json::Object buildEcsV3ScheduleJson(const EcsV3ModuleInfo &info);

// Attach optional ECS v3 fields onto an existing `ecsSystems[]` entry object.
void enrichEcsSystemJson(llvm::json::Object &sysObj, llvm::StringRef fnId,
                         const EcsV3ModuleInfo &info);

} // namespace tsfg::unified
