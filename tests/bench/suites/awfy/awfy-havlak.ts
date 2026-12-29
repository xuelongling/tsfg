// SPDX-License-Identifier: MIT
// @bench-id: awfy-havlak
// @bench-suite: awfy
// @bench-default-inner: 1
// @bench-fuel: 500000000

const UNVISITED: i32 = 2147483647;
const MAXNONBACKPREDS: i32 = 32768;

const BB_TOP: i32 = 0;
const BB_NONHEADER: i32 = 1;
const BB_REDUCIBLE: i32 = 2;
const BB_SELF: i32 = 3;
const BB_IRREDUCIBLE: i32 = 4;
const BB_DEAD: i32 = 5;

class BasicBlock {
  name: i32;
  inEdges: BasicBlock[];
  outEdges: BasicBlock[];

  constructor(name: i32) {
    this.name = name;
    this.inEdges = [];
    this.outEdges = [];
  }

  getNumPred(): i32 {
    return toI32(this.inEdges.length);
  }

  getNumSucc(): i32 {
    return toI32(this.outEdges.length);
  }

  addOutEdge(to: BasicBlock): void {
    this.outEdges.push(to);
  }

  addInEdge(from: BasicBlock): void {
    this.inEdges.push(from);
  }
}

class BasicBlockEdge {
  from: BasicBlock;
  to: BasicBlock;

  constructor(cfg: ControlFlowGraph, fromName: i32, toName: i32) {
    this.from = cfg.createNode(fromName);
    this.to = cfg.createNode(toName);
    this.from.addOutEdge(this.to);
    this.to.addInEdge(this.from);
    cfg.addEdge(this);
  }
}

class ControlFlowGraph {
  basicBlockMap: Map<i32, BasicBlock>;
  blocks: BasicBlock[];
  edgeList: BasicBlockEdge[];
  startNode: BasicBlock | null;

  constructor() {
    this.basicBlockMap = new Map<i32, BasicBlock>();
    this.blocks = [];
    this.edgeList = [];
    this.startNode = null;
  }

  createNode(name: i32): BasicBlock {
    const existing = this.basicBlockMap.get(name);
    if (existing !== undefined) {
      return existing;
    }
    const node: BasicBlock = new BasicBlock(name);
    this.basicBlockMap.set(name, node);
    this.blocks.push(node);
    if (toI32(this.blocks.length) === 1) {
      this.startNode = node;
    }
    return node;
  }

  addEdge(edge: BasicBlockEdge): void {
    this.edgeList.push(edge);
  }

  getNumNodes(): i32 {
    return toI32(this.blocks.length);
  }
}

class SimpleLoop {
  counter: i32;
  basicBlocks: Set<i32>;
  children: SimpleLoop[];
  childIds: Set<i32>;
  parent: SimpleLoop | null;
  header: BasicBlock | null;
  isRoot: bool;
  isReducible: bool;
  nestingLevel: i32;
  depthLevel: i32;

  constructor(counter: i32, bb: BasicBlock | null, isReducible: bool) {
    this.counter = counter;
    this.basicBlocks = new Set<i32>();
    this.children = [];
    this.childIds = new Set<i32>();
    this.parent = null;
    this.header = bb;
    this.isRoot = false;
    this.isReducible = isReducible;
    this.nestingLevel = 0;
    this.depthLevel = 0;
    if (bb !== null) {
      this.basicBlocks.add(bb.name);
    }
  }

  addNode(bb: BasicBlock): void {
    this.basicBlocks.add(bb.name);
  }

  addChildLoop(loop: SimpleLoop): void {
    if (!this.childIds.has(loop.counter)) {
      this.childIds.add(loop.counter);
      this.children.push(loop);
    }
  }

  setParent(parent: SimpleLoop): void {
    this.parent = parent;
    parent.addChildLoop(this);
  }

  setNestingLevel(level: i32): void {
    this.nestingLevel = level;
    if (level === 0) {
      this.isRoot = true;
    }
  }
}

class LoopStructureGraph {
  root: SimpleLoop;
  loops: SimpleLoop[];
  loopCounter: i32;

  constructor() {
    this.loopCounter = 0;
    this.loops = [];
    this.root = this.createNewLoop(null, true);
    this.root.setNestingLevel(0);
  }

  createNewLoop(bb: BasicBlock | null, isReducible: bool): SimpleLoop {
    const loop: SimpleLoop = new SimpleLoop(this.loopCounter, bb, isReducible);
    this.loopCounter = this.loopCounter + 1;
    this.loops.push(loop);
    return loop;
  }

  calculateNestingLevel(): void {
    const n: i32 = toI32(this.loops.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      const liter: SimpleLoop = this.loops[i];
      if (!liter.isRoot && liter.parent === null) {
        liter.setParent(this.root);
      }
    }
    this.calculateNestingLevelRec(this.root, 0);
  }

  calculateNestingLevelRec(loop: SimpleLoop, depth: i32): void {
    loop.depthLevel = depth;
    const cn: i32 = toI32(loop.children.length);
    for (let i: i32 = 0; i < cn; i = i + 1) {
      const liter: SimpleLoop = loop.children[i];
      this.calculateNestingLevelRec(liter, depth + 1);
      const nextLevel: i32 = 1 + liter.nestingLevel;
      if (nextLevel > loop.nestingLevel) {
        loop.setNestingLevel(nextLevel);
      }
    }
  }

  getNumLoops(): i32 {
    return toI32(this.loops.length);
  }
}

class UnionFindNode {
  parent: UnionFindNode | null;
  bb: BasicBlock | null;
  loop: SimpleLoop | null;
  dfsNumber: i32;

  constructor() {
    this.parent = null;
    this.bb = null;
    this.loop = null;
    this.dfsNumber = 0;
  }

  initNode(bb: BasicBlock, dfsNumber: i32): void {
    this.parent = this;
    this.bb = bb;
    this.dfsNumber = dfsNumber;
    this.loop = null;
  }

  findSet(): UnionFindNode {
    const nodeList: UnionFindNode[] = [];
    let node: UnionFindNode = this;
    let p: UnionFindNode | null = node.parent;
    while (p !== null && node !== p) {
      const pp: UnionFindNode | null = p.parent;
      if (pp !== null && p !== pp) {
        nodeList.push(node);
      }
      node = p;
      p = node.parent;
    }
    const n: i32 = toI32(nodeList.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      nodeList[i].unionNode(node);
    }
    return node;
  }

  unionNode(basicBlock: UnionFindNode): void {
    this.parent = basicBlock;
  }
}

function poolContains(pool: UnionFindNode[], target: UnionFindNode): bool {
  const n: i32 = toI32(pool.length);
  for (let i: i32 = 0; i < n; i = i + 1) {
    if (pool[i] === target) {
      return true;
    }
  }
  return false;
}

class HavlakLoopFinder {
  cfg: ControlFlowGraph;
  lsg: LoopStructureGraph;
  nonBackPreds: Set<i32>[];
  backPreds: i32[][];
  number: Map<i32, i32>;
  maxSize: i32;
  header: i32[];
  type: i32[];
  last: i32[];
  nodes: UnionFindNode[];

  constructor(cfg: ControlFlowGraph, lsg: LoopStructureGraph) {
    this.cfg = cfg;
    this.lsg = lsg;
    this.nonBackPreds = [];
    this.backPreds = [];
    this.number = new Map<i32, i32>();
    this.maxSize = 0;
    this.header = [];
    this.type = [];
    this.last = [];
    this.nodes = [];
  }

  isAncestor(w: i32, v: i32): bool {
    return w <= v && v <= this.last[w];
  }

  doDFSIterative(startNode: BasicBlock): void {
    let lastId: i32 = 0;
    this.nodes[0].initNode(startNode, 0);
    this.number.set(startNode.name, 0);
    const stackNode: BasicBlock[] = [startNode];
    const stackCur: i32[] = [0];
    const stackIdx: i32[] = [0];
    while (toI32(stackNode.length) > 0) {
      const top: i32 = toI32(stackNode.length) - 1;
      const curNode: BasicBlock = stackNode[top];
      const edgeIdx: i32 = stackIdx[top];
      const edges: BasicBlock[] = curNode.outEdges;
      if (edgeIdx < toI32(edges.length)) {
        stackIdx[top] = edgeIdx + 1;
        const target: BasicBlock = edges[edgeIdx];
        const num = this.number.get(target.name);
        if (num === undefined || num === UNVISITED) {
          lastId = lastId + 1;
          this.nodes[lastId].initNode(target, lastId);
          this.number.set(target.name, lastId);
          stackNode.push(target);
          stackCur.push(lastId);
          stackIdx.push(0);
        }
      } else {
        const curDfs: i32 = stackCur[top];
        this.last[curDfs] = lastId;
        stackNode.pop();
        stackCur.pop();
        stackIdx.pop();
      }
    }
  }

  initAllNodes(): void {
    const blocks: BasicBlock[] = this.cfg.blocks;
    const n: i32 = toI32(blocks.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      this.number.set(blocks[i].name, UNVISITED);
    }
    const start: BasicBlock | null = this.cfg.startNode;
    if (start !== null) {
      this.doDFSIterative(start);
    }
  }

  identifyEdges(size: i32): void {
    for (let w: i32 = 0; w < size; w = w + 1) {
      this.header[w] = 0;
      this.type[w] = BB_NONHEADER;
      const nodeW: BasicBlock | null = this.nodes[w].bb;
      if (nodeW === null) {
        this.type[w] = BB_DEAD;
      } else {
        this.processEdges(nodeW, w);
      }
    }
  }

  processEdges(nodeW: BasicBlock, w: i32): void {
    const numPred: i32 = nodeW.getNumPred();
    if (numPred > 0) {
      for (let i: i32 = 0; i < numPred; i = i + 1) {
        const nodeV: BasicBlock = nodeW.inEdges[i];
        const v: i32 = this.number.get(nodeV.name) ?? UNVISITED;
        if (v !== UNVISITED) {
          if (this.isAncestor(w, v)) {
            this.backPreds[w].push(v);
          } else {
            this.nonBackPreds[w].add(v);
          }
        }
      }
    }
  }

  stepD(w: i32, nodePool: UnionFindNode[]): void {
    const bps: i32[] = this.backPreds[w];
    const n: i32 = toI32(bps.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      const v: i32 = bps[i];
      if (v !== w) {
        nodePool.push(this.nodes[v].findSet());
      } else {
        this.type[w] = BB_SELF;
      }
    }
  }

  stepEProcessNonBackPreds(
    w: i32,
    nodePool: UnionFindNode[],
    workList: UnionFindNode[],
    x: UnionFindNode,
  ): void {
    const preds: Set<i32> = this.nonBackPreds[x.dfsNumber];
    for (const iter of preds) {
      const y: UnionFindNode = this.nodes[iter];
      const ydash: UnionFindNode = y.findSet();
      if (!this.isAncestor(w, ydash.dfsNumber)) {
        this.type[w] = BB_IRREDUCIBLE;
        this.nonBackPreds[w].add(ydash.dfsNumber);
      } else if (ydash.dfsNumber !== w) {
        if (!poolContains(nodePool, ydash)) {
          workList.push(ydash);
          nodePool.push(ydash);
        }
      }
    }
  }

  setLoopAttributes(w: i32, nodePool: UnionFindNode[], loop: SimpleLoop): void {
    this.nodes[w].loop = loop;
    const n: i32 = toI32(nodePool.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      const node: UnionFindNode = nodePool[i];
      this.header[node.dfsNumber] = w;
      node.unionNode(this.nodes[w]);
      if (node.loop !== null) {
        node.loop.setParent(loop);
      } else if (node.bb !== null) {
        loop.addNode(node.bb);
      }
    }
  }

  findLoops(): void {
    if (this.cfg.startNode === null) {
      return;
    }
    const size: i32 = this.cfg.getNumNodes();
    this.nonBackPreds = [];
    this.backPreds = [];
    this.number = new Map<i32, i32>();
    if (size > this.maxSize) {
      this.header = [];
      this.type = [];
      this.last = [];
      this.nodes = [];
      for (let i: i32 = 0; i < size; i = i + 1) {
        this.header.push(0);
        this.type.push(BB_TOP);
        this.last.push(0);
        this.nodes.push(new UnionFindNode());
      }
      this.maxSize = size;
    } else {
      for (let i: i32 = 0; i < size; i = i + 1) {
        this.nodes[i] = new UnionFindNode();
      }
    }
    for (let i: i32 = 0; i < size; i = i + 1) {
      this.nonBackPreds.push(new Set<i32>());
      this.backPreds.push([]);
    }

    this.initAllNodes();
    this.identifyEdges(size);
    this.header[0] = 0;

    for (let w: i32 = size - 1; w >= 0; w = w - 1) {
      const nodePool: UnionFindNode[] = [];
      const nodeW: BasicBlock | null = this.nodes[w].bb;
      if (nodeW !== null) {
        this.stepD(w, nodePool);
        const workList: UnionFindNode[] = [];
        const pn: i32 = toI32(nodePool.length);
        for (let i: i32 = 0; i < pn; i = i + 1) {
          workList.push(nodePool[i]);
        }
        if (pn !== 0) {
          this.type[w] = BB_REDUCIBLE;
        }
        let wlHead: i32 = 0;
        while (wlHead < toI32(workList.length)) {
          const x: UnionFindNode = workList[wlHead];
          wlHead = wlHead + 1;
          const nonBackSize: i32 = toI32(this.nonBackPreds[x.dfsNumber].size);
          if (nonBackSize > MAXNONBACKPREDS) {
            return;
          }
          this.stepEProcessNonBackPreds(w, nodePool, workList, x);
        }
        if (toI32(nodePool.length) > 0 || this.type[w] === BB_SELF) {
          const loop: SimpleLoop = this.lsg.createNewLoop(nodeW, this.type[w] !== BB_IRREDUCIBLE);
          this.setLoopAttributes(w, nodePool, loop);
        }
      }
    }
  }
}

class LoopTesterApp {
  cfg: ControlFlowGraph;
  lsg: LoopStructureGraph;

  constructor() {
    this.cfg = new ControlFlowGraph();
    this.lsg = new LoopStructureGraph();
    this.cfg.createNode(0);
  }

  buildDiamond(start: i32): i32 {
    const bb0: i32 = start;
    new BasicBlockEdge(this.cfg, bb0, bb0 + 1);
    new BasicBlockEdge(this.cfg, bb0, bb0 + 2);
    new BasicBlockEdge(this.cfg, bb0 + 1, bb0 + 3);
    new BasicBlockEdge(this.cfg, bb0 + 2, bb0 + 3);
    return bb0 + 3;
  }

  buildConnect(start: i32, end: i32): void {
    new BasicBlockEdge(this.cfg, start, end);
  }

  buildStraight(start: i32, n: i32): i32 {
    for (let i: i32 = 0; i < n; i = i + 1) {
      this.buildConnect(start + i, start + i + 1);
    }
    return start + n;
  }

  buildBaseLoop(from: i32): i32 {
    const header: i32 = this.buildStraight(from, 1);
    const diamond1: i32 = this.buildDiamond(header);
    const d11: i32 = this.buildStraight(diamond1, 1);
    const diamond2: i32 = this.buildDiamond(d11);
    let footer: i32 = this.buildStraight(diamond2, 1);
    this.buildConnect(diamond2, d11);
    this.buildConnect(diamond1, header);
    this.buildConnect(footer, from);
    footer = this.buildStraight(footer, 1);
    return footer;
  }

  constructSimpleCFG(): void {
    this.cfg.createNode(0);
    this.buildBaseLoop(0);
    this.cfg.createNode(1);
    new BasicBlockEdge(this.cfg, 0, 2);
  }

  findLoops(loopStructure: LoopStructureGraph): void {
    const finder: HavlakLoopFinder = new HavlakLoopFinder(this.cfg, loopStructure);
    finder.findLoops();
  }

  addDummyLoops(numDummyLoops: i32): void {
    for (let i: i32 = 0; i < numDummyLoops; i = i + 1) {
      this.findLoops(this.lsg);
    }
  }

  constructCFG(parLoops: i32, pparLoops: i32, ppparLoops: i32): void {
    let n: i32 = 2;
    for (let parlooptrees: i32 = 0; parlooptrees < parLoops; parlooptrees = parlooptrees + 1) {
      this.cfg.createNode(n + 1);
      this.buildConnect(2, n + 1);
      n = n + 1;
      for (let i: i32 = 0; i < pparLoops; i = i + 1) {
        const top: i32 = n;
        n = this.buildStraight(n, 1);
        for (let j: i32 = 0; j < ppparLoops; j = j + 1) {
          n = this.buildBaseLoop(n);
        }
        const bottom: i32 = this.buildStraight(n, 1);
        this.buildConnect(n, top);
        n = bottom;
      }
      this.buildConnect(n, 1);
    }
  }

  run(
    numDummyLoops: i32,
    findLoopIterations: i32,
    parLoops: i32,
    pparLoops: i32,
    ppparLoops: i32,
  ): i32[] {
    this.constructSimpleCFG();
    this.addDummyLoops(numDummyLoops);
    this.constructCFG(parLoops, pparLoops, ppparLoops);
    this.findLoops(this.lsg);
    for (let i: i32 = 0; i < findLoopIterations; i = i + 1) {
      this.findLoops(new LoopStructureGraph());
    }
    this.lsg.calculateNestingLevel();
    return [this.lsg.getNumLoops(), this.cfg.getNumNodes()];
  }
}

function verifyHavlak(foundLoops: i32, numNodes: i32, inner: i32): bool {
  if (numNodes !== 5213) {
    return false;
  }
  if (inner === 15000) { return foundLoops === 46602; }
  if (inner === 1500) { return foundLoops === 6102; }
  if (inner === 150) { return foundLoops === 2052; }
  if (inner === 15) { return foundLoops === 1647; }
  if (inner === 1) { return foundLoops === 1605; }
  return foundLoops === 1602 + 3 * inner;
}

export function main(inner: i32): i32 {
  const n: i32 = inner < 1 ? 1 : inner;
  const app: LoopTesterApp = new LoopTesterApp();
  const res: i32[] = app.run(n, 50, 10, 10, 5);
  const foundLoops: i32 = res[0];
  const numNodes: i32 = res[1];
  if (!verifyHavlak(foundLoops, numNodes, n)) {
    return -1;
  }
  return wrapI32(foundLoops * 10000 + numNodes);
}
