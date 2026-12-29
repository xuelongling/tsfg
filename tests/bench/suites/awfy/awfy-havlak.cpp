// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"

#include <cstdint>
#include <memory>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace {

constexpr int32_t UNVISITED = 2147483647;
constexpr int32_t MAXNONBACKPREDS = 32768;

constexpr int32_t BB_TOP = 0;
constexpr int32_t BB_NONHEADER = 1;
constexpr int32_t BB_REDUCIBLE = 2;
constexpr int32_t BB_SELF = 3;
constexpr int32_t BB_IRREDUCIBLE = 4;
constexpr int32_t BB_DEAD = 5;

struct BasicBlock {
  int32_t name;
  std::vector<BasicBlock*> inEdges;
  std::vector<BasicBlock*> outEdges;

  explicit BasicBlock(int32_t n) : name(n) {}
  int32_t getNumPred() const { return static_cast<int32_t>(inEdges.size()); }
  int32_t getNumSucc() const { return static_cast<int32_t>(outEdges.size()); }
  void addOutEdge(BasicBlock* to) { outEdges.push_back(to); }
  void addInEdge(BasicBlock* from) { inEdges.push_back(from); }
};

struct BasicBlockEdge {
  BasicBlock* from;
  BasicBlock* to;
};

class ControlFlowGraph {
 public:
  std::unordered_map<int32_t, BasicBlock*> basicBlockMap;
  std::vector<std::unique_ptr<BasicBlock>> ownedBlocks;
  std::vector<BasicBlock*> blocks;
  std::vector<BasicBlockEdge> edgeList;
  BasicBlock* startNode = nullptr;

  BasicBlock* createNode(int32_t name) {
    auto it = basicBlockMap.find(name);
    if (it != basicBlockMap.end()) return it->second;
    auto node = std::make_unique<BasicBlock>(name);
    BasicBlock* raw = node.get();
    ownedBlocks.push_back(std::move(node));
    basicBlockMap[name] = raw;
    blocks.push_back(raw);
    if (blocks.size() == 1) startNode = raw;
    return raw;
  }

  void addEdge(int32_t fromName, int32_t toName) {
    BasicBlock* from = createNode(fromName);
    BasicBlock* to = createNode(toName);
    from->addOutEdge(to);
    to->addInEdge(from);
    edgeList.push_back(BasicBlockEdge{from, to});
  }

  int32_t getNumNodes() const { return static_cast<int32_t>(blocks.size()); }
};

class SimpleLoop {
 public:
  int32_t counter;
  std::unordered_set<int32_t> basicBlocks;
  std::vector<SimpleLoop*> children;
  std::unordered_set<int32_t> childIds;
  SimpleLoop* parent = nullptr;
  BasicBlock* header;
  bool isRoot = false;
  bool isReducible;
  int32_t nestingLevel = 0;
  int32_t depthLevel = 0;

  SimpleLoop(int32_t c, BasicBlock* bb, bool reducible)
      : counter(c), header(bb), isReducible(reducible) {
    if (bb != nullptr) basicBlocks.insert(bb->name);
  }

  void addNode(BasicBlock* bb) { basicBlocks.insert(bb->name); }

  void addChildLoop(SimpleLoop* loop) {
    if (childIds.insert(loop->counter).second) {
      children.push_back(loop);
    }
  }

  void setParent(SimpleLoop* p) {
    parent = p;
    p->addChildLoop(this);
  }

  void setNestingLevel(int32_t level) {
    nestingLevel = level;
    if (level == 0) isRoot = true;
  }
};

class LoopStructureGraph {
 public:
  std::vector<std::unique_ptr<SimpleLoop>> ownedLoops;
  std::vector<SimpleLoop*> loops;
  SimpleLoop* root = nullptr;
  int32_t loopCounter = 0;

  LoopStructureGraph() {
    root = createNewLoop(nullptr, true);
    root->setNestingLevel(0);
  }

  SimpleLoop* createNewLoop(BasicBlock* bb, bool isReducible) {
    auto l = std::make_unique<SimpleLoop>(loopCounter++, bb, isReducible);
    SimpleLoop* raw = l.get();
    ownedLoops.push_back(std::move(l));
    loops.push_back(raw);
    return raw;
  }

  void calculateNestingLevel() {
    for (SimpleLoop* liter : loops) {
      if (!liter->isRoot && liter->parent == nullptr) {
        liter->setParent(root);
      }
    }
    calculateNestingLevelRec(root, 0);
  }

  void calculateNestingLevelRec(SimpleLoop* loop, int32_t depth) {
    loop->depthLevel = depth;
    for (SimpleLoop* liter : loop->children) {
      calculateNestingLevelRec(liter, depth + 1);
      int32_t nextLevel = 1 + liter->nestingLevel;
      if (nextLevel > loop->nestingLevel) {
        loop->setNestingLevel(nextLevel);
      }
    }
  }

  int32_t getNumLoops() const { return static_cast<int32_t>(loops.size()); }
};

class UnionFindNode {
 public:
  UnionFindNode* parent = nullptr;
  BasicBlock* bb = nullptr;
  SimpleLoop* loop = nullptr;
  int32_t dfsNumber = 0;

  void initNode(BasicBlock* b, int32_t dfs) {
    parent = this;
    bb = b;
    dfsNumber = dfs;
    loop = nullptr;
  }

  UnionFindNode* findSet() {
    std::vector<UnionFindNode*> nodeList;
    UnionFindNode* node = this;
    while (node->parent != nullptr && node != node->parent) {
      UnionFindNode* p = node->parent;
      if (p->parent != nullptr && p != p->parent) {
        nodeList.push_back(node);
      }
      node = p;
    }
    for (UnionFindNode* item : nodeList) {
      item->unionNode(node);
    }
    return node;
  }

  void unionNode(UnionFindNode* b) { parent = b; }
};

static bool poolContains(const std::vector<UnionFindNode*>& pool, const UnionFindNode* target) {
  for (const UnionFindNode* item : pool) {
    if (item == target) return true;
  }
  return false;
}

class HavlakLoopFinder {
 public:
  ControlFlowGraph& cfg;
  LoopStructureGraph& lsg;
  std::vector<std::unordered_set<int32_t>> nonBackPreds;
  std::vector<std::vector<int32_t>> backPreds;
  std::unordered_map<int32_t, int32_t> number;
  std::vector<int32_t> header;
  std::vector<int32_t> type;
  std::vector<int32_t> last;
  std::vector<UnionFindNode> nodes;

  HavlakLoopFinder(ControlFlowGraph& c, LoopStructureGraph& l) : cfg(c), lsg(l) {}

  bool isAncestor(int32_t w, int32_t v) const {
    return w <= v && v <= last[static_cast<size_t>(w)];
  }

  void doDFSIterative(BasicBlock* startNode) {
    int32_t lastId = 0;
    nodes[0].initNode(startNode, 0);
    number[startNode->name] = 0;
    std::vector<BasicBlock*> stackNode = {startNode};
    std::vector<int32_t> stackCur = {0};
    std::vector<size_t> stackIdx = {0};
    while (!stackNode.empty()) {
      BasicBlock* curNode = stackNode.back();
      size_t edgeIdx = stackIdx.back();
      const auto& edges = curNode->outEdges;
      if (edgeIdx < edges.size()) {
        stackIdx.back() = edgeIdx + 1;
        BasicBlock* target = edges[edgeIdx];
        auto it = number.find(target->name);
        if (it == number.end() || it->second == UNVISITED) {
          lastId += 1;
          nodes[static_cast<size_t>(lastId)].initNode(target, lastId);
          number[target->name] = lastId;
          stackNode.push_back(target);
          stackCur.push_back(lastId);
          stackIdx.push_back(0);
        }
      } else {
        int32_t curDfs = stackCur.back();
        last[static_cast<size_t>(curDfs)] = lastId;
        stackNode.pop_back();
        stackCur.pop_back();
        stackIdx.pop_back();
      }
    }
  }

  void initAllNodes() {
    for (BasicBlock* bb : cfg.blocks) {
      number[bb->name] = UNVISITED;
    }
    if (cfg.startNode != nullptr) {
      doDFSIterative(cfg.startNode);
    }
  }

  void identifyEdges(int32_t size) {
    for (int32_t w = 0; w < size; ++w) {
      header[static_cast<size_t>(w)] = 0;
      type[static_cast<size_t>(w)] = BB_NONHEADER;
      BasicBlock* nodeW = nodes[static_cast<size_t>(w)].bb;
      if (nodeW == nullptr) {
        type[static_cast<size_t>(w)] = BB_DEAD;
      } else {
        processEdges(nodeW, w);
      }
    }
  }

  void processEdges(BasicBlock* nodeW, int32_t w) {
    if (nodeW->getNumPred() > 0) {
      for (BasicBlock* nodeV : nodeW->inEdges) {
        auto it = number.find(nodeV->name);
        int32_t v = (it != number.end()) ? it->second : UNVISITED;
        if (v != UNVISITED) {
          if (isAncestor(w, v)) {
            backPreds[static_cast<size_t>(w)].push_back(v);
          } else {
            nonBackPreds[static_cast<size_t>(w)].insert(v);
          }
        }
      }
    }
  }

  void stepD(int32_t w, std::vector<UnionFindNode*>& nodePool) {
    for (int32_t v : backPreds[static_cast<size_t>(w)]) {
      if (v != w) {
        nodePool.push_back(nodes[static_cast<size_t>(v)].findSet());
      } else {
        type[static_cast<size_t>(w)] = BB_SELF;
      }
    }
  }

  void stepEProcessNonBackPreds(int32_t w, std::vector<UnionFindNode*>& nodePool,
                                std::vector<UnionFindNode*>& workList, UnionFindNode* x) {
    const auto& preds = nonBackPreds[static_cast<size_t>(x->dfsNumber)];
    for (int32_t iter : preds) {
      UnionFindNode* y = &nodes[static_cast<size_t>(iter)];
      UnionFindNode* ydash = y->findSet();
      if (!isAncestor(w, ydash->dfsNumber)) {
        type[static_cast<size_t>(w)] = BB_IRREDUCIBLE;
        nonBackPreds[static_cast<size_t>(w)].insert(ydash->dfsNumber);
      } else if (ydash->dfsNumber != w) {
        if (!poolContains(nodePool, ydash)) {
          workList.push_back(ydash);
          nodePool.push_back(ydash);
        }
      }
    }
  }

  void setLoopAttributes(int32_t w, const std::vector<UnionFindNode*>& nodePool, SimpleLoop* loop) {
    nodes[static_cast<size_t>(w)].loop = loop;
    for (UnionFindNode* node : nodePool) {
      header[static_cast<size_t>(node->dfsNumber)] = w;
      node->unionNode(&nodes[static_cast<size_t>(w)]);
      if (node->loop != nullptr) {
        node->loop->setParent(loop);
      } else if (node->bb != nullptr) {
        loop->addNode(node->bb);
      }
    }
  }

  void findLoops() {
    if (cfg.startNode == nullptr) return;
    int32_t size = cfg.getNumNodes();
    size_t sz = static_cast<size_t>(size);
    nonBackPreds.assign(sz, {});
    backPreds.assign(sz, {});
    number.clear();
    header.assign(sz, 0);
    type.assign(sz, BB_TOP);
    last.assign(sz, 0);
    nodes.assign(sz, UnionFindNode{});

    initAllNodes();
    identifyEdges(size);
    header[0] = 0;

    for (int32_t w = size - 1; w >= 0; --w) {
      std::vector<UnionFindNode*> nodePool;
      BasicBlock* nodeW = nodes[static_cast<size_t>(w)].bb;
      if (nodeW != nullptr) {
        stepD(w, nodePool);
        std::vector<UnionFindNode*> workList = nodePool;
        if (!nodePool.empty()) type[static_cast<size_t>(w)] = BB_REDUCIBLE;
        size_t wlHead = 0;
        while (wlHead < workList.size()) {
          UnionFindNode* x = workList[wlHead++];
          int32_t nonBackSize = static_cast<int32_t>(
              nonBackPreds[static_cast<size_t>(x->dfsNumber)].size());
          if (nonBackSize > MAXNONBACKPREDS) return;
          stepEProcessNonBackPreds(w, nodePool, workList, x);
        }
        if (!nodePool.empty() || type[static_cast<size_t>(w)] == BB_SELF) {
          SimpleLoop* loop = lsg.createNewLoop(nodeW, type[static_cast<size_t>(w)] != BB_IRREDUCIBLE);
          setLoopAttributes(w, nodePool, loop);
        }
      }
    }
  }
};

class LoopTesterApp {
 public:
  ControlFlowGraph cfg;
  LoopStructureGraph lsg;

  LoopTesterApp() { cfg.createNode(0); }

  int32_t buildDiamond(int32_t start) {
    int32_t bb0 = start;
    cfg.addEdge(bb0, bb0 + 1);
    cfg.addEdge(bb0, bb0 + 2);
    cfg.addEdge(bb0 + 1, bb0 + 3);
    cfg.addEdge(bb0 + 2, bb0 + 3);
    return bb0 + 3;
  }

  void buildConnect(int32_t start, int32_t end) { cfg.addEdge(start, end); }

  int32_t buildStraight(int32_t start, int32_t n) {
    for (int32_t i = 0; i < n; ++i) buildConnect(start + i, start + i + 1);
    return start + n;
  }

  int32_t buildBaseLoop(int32_t from) {
    int32_t header = buildStraight(from, 1);
    int32_t diamond1 = buildDiamond(header);
    int32_t d11 = buildStraight(diamond1, 1);
    int32_t diamond2 = buildDiamond(d11);
    int32_t footer = buildStraight(diamond2, 1);
    buildConnect(diamond2, d11);
    buildConnect(diamond1, header);
    buildConnect(footer, from);
    footer = buildStraight(footer, 1);
    return footer;
  }

  void constructSimpleCFG() {
    cfg.createNode(0);
    buildBaseLoop(0);
    cfg.createNode(1);
    cfg.addEdge(0, 2);
  }

  void findLoops(LoopStructureGraph& loopStructure) {
    HavlakLoopFinder finder(cfg, loopStructure);
    finder.findLoops();
  }

  void addDummyLoops(int32_t numDummyLoops) {
    for (int32_t i = 0; i < numDummyLoops; ++i) findLoops(lsg);
  }

  void constructCFG(int32_t parLoops, int32_t pparLoops, int32_t ppparLoops) {
    int32_t n = 2;
    for (int32_t p = 0; p < parLoops; ++p) {
      cfg.createNode(n + 1);
      buildConnect(2, n + 1);
      n += 1;
      for (int32_t i = 0; i < pparLoops; ++i) {
        int32_t top = n;
        n = buildStraight(n, 1);
        for (int32_t j = 0; j < ppparLoops; ++j) n = buildBaseLoop(n);
        int32_t bottom = buildStraight(n, 1);
        buildConnect(n, top);
        n = bottom;
      }
      buildConnect(n, 1);
    }
  }

  std::pair<int32_t, int32_t> run(int32_t numDummyLoops, int32_t findLoopIterations,
                                  int32_t parLoops, int32_t pparLoops, int32_t ppparLoops) {
    constructSimpleCFG();
    addDummyLoops(numDummyLoops);
    constructCFG(parLoops, pparLoops, ppparLoops);
    findLoops(lsg);
    for (int32_t i = 0; i < findLoopIterations; ++i) {
      LoopStructureGraph tmp;
      findLoops(tmp);
    }
    lsg.calculateNestingLevel();
    return {lsg.getNumLoops(), cfg.getNumNodes()};
  }
};

static bool verifyHavlak(int32_t foundLoops, int32_t numNodes, int32_t inner) {
  if (numNodes != 5213) return false;
  if (inner == 15000) return foundLoops == 46602;
  if (inner == 1500) return foundLoops == 6102;
  if (inner == 150) return foundLoops == 2052;
  if (inner == 15) return foundLoops == 1647;
  if (inner == 1) return foundLoops == 1605;
  return foundLoops == 1602 + 3 * inner;
}

}  // namespace

static int32_t bench_main(int32_t inner) {
  int32_t n = inner < 1 ? 1 : inner;
  LoopTesterApp app;
  auto [foundLoops, numNodes] = app.run(n, 50, 10, 10, 5);
  if (!verifyHavlak(foundLoops, numNodes, n)) return -1;
  uint32_t acc = static_cast<uint32_t>(foundLoops) * 10000u + static_cast<uint32_t>(numNodes);
  return static_cast<int32_t>(acc);
}

TSFG_BENCH_MAIN(bench_main)
