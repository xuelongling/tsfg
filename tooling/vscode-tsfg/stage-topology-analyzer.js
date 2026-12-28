// SPDX-License-Identifier: MIT
// Pure Wave Topology & Conflict Analyzer for `tsfg.tmeta` (1.4.0 / 1.5.0 / 1.6.0).
// Computes deterministic parallel execution Waves, blocking conflict edges
// (Write/Write, Write/Read, Lookup<Write>, declared conflicts), @stage partial-order
// edges, and conflict-free Accumulate<C> parallel channels.
'use strict';

const ACCUMULATE_OPS = new Set(['add', 'and', 'max', 'min', 'mul', 'or', 'sub', 'xor']);

function asStringArray(value) {
  if (!Array.isArray(value)) return [];
  const out = [];
  for (const item of value) {
    if (typeof item === 'string' && item.trim().length > 0) {
      out.push(item.trim());
    }
  }
  return out;
}

function uniqueSorted(values) {
  return [...new Set(values)].sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
}

function unwrapTmetaPayload(input) {
  let obj = input;
  if (typeof input === 'string') {
    obj = JSON.parse(input);
  }
  if (!obj || typeof obj !== 'object' || Array.isArray(obj)) {
    throw new TypeError('tsfg stage topology: expected .tmeta JSON object or string');
  }
  if (obj.family === 'tsfg.tmeta' && obj.payload !== undefined) {
    const payload = typeof obj.payload === 'string' ? JSON.parse(obj.payload) : obj.payload;
    if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
      throw new TypeError('tsfg stage topology: malformed tsfg.tmeta envelope payload');
    }
    return { envelope: obj, payload };
  }
  return { envelope: null, payload: obj };
}

function detectSchemaHint(payload) {
  if (
    Array.isArray(payload.accumulateQueries) ||
    Array.isArray(payload.dodLayouts) ||
    Array.isArray(payload.gpuKernels)
  ) {
    return '1.6.0';
  }
  if (Array.isArray(payload.functionHashes)) {
    return '1.5.0';
  }
  if (Array.isArray(payload.coroutines)) {
    return '1.4.0';
  }
  return '1.4.0-compat';
}

function parseAccessToken(raw, target) {
  if (typeof raw === 'string') {
    const m = /^Lookup<\s*(Read|Write)\s*<\s*([A-Za-z_][\w]*)\s*>\s*>$/.exec(raw.trim());
    if (m) {
      if (m[1] === 'Write') target.lookupWrites.push(m[2]);
      else target.lookupReads.push(m[2]);
      return;
    }
    const acc = /^Accumulate<\s*([A-Za-z_][\w]*)(?:\.([A-Za-z_][\w]*))?(?:\s*,\s*([^\s>,]+))?\s*>$/.exec(raw.trim());
    if (acc) {
      const rawOp = acc[3] ? acc[3].trim().toLowerCase() : 'add';
      target.accumulates.push({
        compName: acc[1],
        fieldName: acc[2] || '*',
        opKind: rawOp,
      });
      return;
    }
    const rw = /^(Read|Write)\s*<\s*([A-Za-z_][\w]*)\s*>$/.exec(raw.trim());
    if (rw) {
      if (rw[1] === 'Write') target.writes.push(rw[2]);
      else target.reads.push(rw[2]);
    }
    return;
  }
  if (!raw || typeof raw !== 'object') return;
  const comp = typeof raw.component === 'string'
    ? raw.component.trim()
    : (typeof raw.compName === 'string' ? raw.compName.trim() : '');
  if (!comp) return;
  const mode = String(raw.access || raw.mode || raw.kind || '').trim().toLowerCase();
  if (mode === 'write') target.writes.push(comp);
  else if (mode === 'read') target.reads.push(comp);
  else if (mode === 'lookup_write' || mode === 'lookupwrite' || mode === 'lookup<write>') target.lookupWrites.push(comp);
  else if (mode === 'lookup_read' || mode === 'lookupread' || mode === 'lookup<read>') target.lookupReads.push(comp);
  else if (mode === 'accumulate') {
    const fieldName = typeof raw.fieldName === 'string' && raw.fieldName.trim() ? raw.fieldName.trim() : '*';
    const rawOp = (typeof raw.opKind === 'string' && raw.opKind.trim())
      ? raw.opKind.trim().toLowerCase()
      : ((typeof raw.op === 'string' && raw.op.trim()) ? raw.op.trim().toLowerCase() : 'add');
    target.accumulates.push({
      compName: comp,
      fieldName,
      opKind: rawOp,
    });
  } else if (mode === 'with') target.withComponents.push(comp);
  else if (mode === 'without') target.withoutComponents.push(comp);
  else if (mode === 'changed') target.changedComponents.push(comp);
}

function normalizeSystemEntry(raw, accBySystem) {
  const name = typeof raw.name === 'string' ? raw.name.trim() : '';
  if (!name) return null;
  const buckets = {
    reads: asStringArray(raw.reads),
    writes: asStringArray(raw.writes),
    lookupReads: asStringArray(raw.lookupReads),
    lookupWrites: asStringArray(raw.lookupWrites),
    withComponents: asStringArray(raw.withComponents),
    withoutComponents: asStringArray(raw.withoutComponents),
    changedComponents: asStringArray(raw.changedComponents),
    accumulates: [],
  };

  if (Array.isArray(raw.accesses)) {
    for (const acc of raw.accesses) parseAccessToken(acc, buckets);
  }
  if (Array.isArray(raw.lookups)) {
    for (const lk of raw.lookups) {
      if (typeof lk === 'string') {
        parseAccessToken(lk, buckets);
      } else if (lk && typeof lk === 'object') {
        const mode = String(lk.access || lk.mode || 'read').toLowerCase();
        const comp = typeof lk.component === 'string' ? lk.component.trim() : '';
        if (comp) {
          if (mode.includes('write')) buckets.lookupWrites.push(comp);
          else buckets.lookupReads.push(comp);
        }
      }
    }
  }
  for (const rawAcc of [...(Array.isArray(raw.accumulates) ? raw.accumulates : []), ...(Array.isArray(raw.accumulate) ? raw.accumulate : [])]) {
    if (typeof rawAcc === 'string') {
      parseAccessToken(rawAcc, buckets);
    } else if (rawAcc && typeof rawAcc === 'object') {
      const compName = String(rawAcc.compName || rawAcc.component || '').trim();
      const fieldName = String(rawAcc.fieldName || rawAcc.field || '*').trim();
      const rawOpStr = (typeof rawAcc.opKind === 'string' && rawAcc.opKind.trim())
        ? rawAcc.opKind
        : (typeof rawAcc.op === 'string' && rawAcc.op.trim() ? rawAcc.op : 'add');
      const opKind = rawOpStr.trim().toLowerCase();
      if (compName) {
        buckets.accumulates.push({
          compName,
          fieldName: fieldName || '*',
          opKind,
        });
      }
    }
  }

  for (const entry of accBySystem.get(name) || []) {
    buckets.accumulates.push(entry);
  }

  const accSeen = new Set();
  const dedupAcc = [];
  for (const a of buckets.accumulates) {
    const key = `${a.compName}\0${a.fieldName}\0${a.opKind}`;
    if (!accSeen.has(key)) {
      accSeen.add(key);
      dedupAcc.push(a);
    }
  }
  dedupAcc.sort((a, b) =>
    a.compName.localeCompare(b.compName) ||
    a.fieldName.localeCompare(b.fieldName) ||
    a.opKind.localeCompare(b.opKind),
  );

  return {
    name,
    stage: typeof raw.stage === 'string' && raw.stage.trim() ? raw.stage.trim() : null,
    reads: uniqueSorted(buckets.reads),
    writes: uniqueSorted(buckets.writes),
    lookupReads: uniqueSorted(buckets.lookupReads),
    lookupWrites: uniqueSorted(buckets.lookupWrites),
    withComponents: uniqueSorted(buckets.withComponents),
    withoutComponents: uniqueSorted(buckets.withoutComponents),
    changedComponents: uniqueSorted(buckets.changedComponents),
    accumulates: dedupAcc,
    declaredConflicts: uniqueSorted(asStringArray(raw.conflictsWith)),
    after: uniqueSorted(asStringArray(raw.after)),
    before: uniqueSorted(asStringArray(raw.before)),
  };
}

function addOrderedEdge(edgeMap, from, to, kind, label) {
  if (!from || !to || from === to) return;
  const key = `${from}\0${to}\0${kind}`;
  if (!edgeMap.has(key)) {
    edgeMap.set(key, { from, to, kind, label: label || kind });
  }
}

function collectStageGraph(payload, systemsByName) {
  const orderedEdgeMap = new Map();
  const stageMembers = new Map();
  const stageOrderNames = [];

  const registerStage = (stageName) => {
    if (!stageName) return;
    if (!stageMembers.has(stageName)) {
      stageMembers.set(stageName, new Set());
      stageOrderNames.push(stageName);
    }
  };

  for (const sys of systemsByName.values()) {
    if (sys.stage) {
      registerStage(sys.stage);
      stageMembers.get(sys.stage).add(sys.name);
    }
    for (const dep of sys.after) {
      if (systemsByName.has(dep)) addOrderedEdge(orderedEdgeMap, dep, sys.name, 'stage', `after ${dep}`);
    }
    for (const next of sys.before) {
      if (systemsByName.has(next)) addOrderedEdge(orderedEdgeMap, sys.name, next, 'stage', `before ${next}`);
    }
  }

  const stageDeps = [];
  if (Array.isArray(payload.stages)) {
    for (const st of payload.stages) {
      if (!st || typeof st !== 'object') continue;
      const sName = typeof st.name === 'string' ? st.name.trim() : '';
      if (!sName) continue;
      registerStage(sName);
      for (const sysName of asStringArray(st.systems)) {
        if (systemsByName.has(sysName)) {
          stageMembers.get(sName).add(sysName);
          if (!systemsByName.get(sysName).stage) {
            systemsByName.get(sysName).stage = sName;
          }
        }
      }
      for (const dep of asStringArray(st.after)) {
        stageDeps.push({ from: dep, to: sName });
      }
      for (const next of asStringArray(st.before)) {
        stageDeps.push({ from: sName, to: next });
      }
    }
  }

  for (const rawEdge of [
    ...(Array.isArray(payload.stageEdges) ? payload.stageEdges : []),
    ...(Array.isArray(payload.partialOrder) ? payload.partialOrder : []),
    ...(Array.isArray(payload.stageOrder) ? payload.stageOrder : []),
  ]) {
    if (!rawEdge || typeof rawEdge !== 'object') continue;
    const from = String(rawEdge.from || rawEdge.before || '').trim();
    const to = String(rawEdge.to || rawEdge.after || '').trim();
    const label = typeof rawEdge.label === 'string' && rawEdge.label.trim()
      ? rawEdge.label.trim()
      : (typeof rawEdge.reason === 'string' && rawEdge.reason.trim() ? rawEdge.reason.trim() : `${from} -> ${to}`);
    if (!from || !to) continue;
    if (systemsByName.has(from) && systemsByName.has(to)) {
      addOrderedEdge(orderedEdgeMap, from, to, 'stage', label);
    } else if (stageMembers.has(from) && stageMembers.has(to)) {
      stageDeps.push({ from, to });
    }
  }

  for (const dep of stageDeps) {
    const fromMembers = stageMembers.get(dep.from);
    const toMembers = stageMembers.get(dep.to);
    if (!fromMembers || !toMembers) continue;
    for (const u of fromMembers) {
      for (const v of toMembers) {
        addOrderedEdge(orderedEdgeMap, u, v, 'stage_barrier', `@stage ${dep.from} -> ${dep.to}`);
      }
    }
  }

  const stages = stageOrderNames.map((name) => ({
    name,
    systems: uniqueSorted([...stageMembers.get(name)]),
  }));

  const stageEdges = [...orderedEdgeMap.values()].sort((a, b) =>
    a.from.localeCompare(b.from) || a.to.localeCompare(b.to) || a.kind.localeCompare(b.kind),
  );

  return { stages, stageEdges };
}

function intersectSorted(a, b) {
  const bSet = new Set(b);
  return a.filter((x) => bSet.has(x));
}

function computeConflictsAndAccumulates(systems) {
  const conflictEdges = [];
  const blockingPairs = new Map();
  const ensureBlocking = (a, b) => {
    if (!blockingPairs.has(a)) blockingPairs.set(a, new Set());
    if (!blockingPairs.has(b)) blockingPairs.set(b, new Set());
    blockingPairs.get(a).add(b);
    blockingPairs.get(b).add(a);
  };

  for (let i = 0; i < systems.length; i++) {
    for (let j = i + 1; j < systems.length; j++) {
      const a = systems[i];
      const b = systems[j];

      const ww = intersectSorted(a.writes, b.writes);
      if (ww.length > 0) {
        conflictEdges.push({ from: a.name, to: b.name, kind: 'write-write', components: ww, blocking: true });
        ensureBlocking(a.name, b.name);
      }

      const lw = uniqueSorted([
        ...intersectSorted(a.lookupWrites, b.writes),
        ...intersectSorted(a.lookupWrites, b.lookupWrites),
        ...intersectSorted(a.lookupWrites, b.reads),
        ...intersectSorted(a.lookupWrites, b.lookupReads),
        ...intersectSorted(b.lookupWrites, a.writes),
        ...intersectSorted(b.lookupWrites, a.reads),
        ...intersectSorted(b.lookupWrites, a.lookupReads),
      ]);
      if (lw.length > 0) {
        conflictEdges.push({ from: a.name, to: b.name, kind: 'lookup-write', components: lw, blocking: true });
        ensureBlocking(a.name, b.name);
      }

      const wr = uniqueSorted([
        ...intersectSorted(a.writes, b.reads),
        ...intersectSorted(a.writes, b.lookupReads),
        ...intersectSorted(a.writes, b.changedComponents),
        ...intersectSorted(b.writes, a.reads),
        ...intersectSorted(b.writes, a.lookupReads),
        ...intersectSorted(b.writes, a.changedComponents),
      ]);
      if (wr.length > 0) {
        conflictEdges.push({ from: a.name, to: b.name, kind: 'write-read', components: wr, blocking: true });
        ensureBlocking(a.name, b.name);
      }

      const aAccComps = uniqueSorted(a.accumulates.map((x) => x.compName));
      const bAccComps = uniqueSorted(b.accumulates.map((x) => x.compName));
      const accWrite = uniqueSorted([
        ...intersectSorted(aAccComps, b.writes),
        ...intersectSorted(aAccComps, b.lookupWrites),
        ...intersectSorted(bAccComps, a.writes),
        ...intersectSorted(bAccComps, a.lookupWrites),
      ]);
      if (accWrite.length > 0) {
        conflictEdges.push({ from: a.name, to: b.name, kind: 'accumulate-write', components: accWrite, blocking: true });
        ensureBlocking(a.name, b.name);
      }

      const accRead = uniqueSorted([
        ...intersectSorted(aAccComps, b.reads),
        ...intersectSorted(aAccComps, b.lookupReads),
        ...intersectSorted(aAccComps, b.changedComponents),
        ...intersectSorted(bAccComps, a.reads),
        ...intersectSorted(bAccComps, a.lookupReads),
        ...intersectSorted(bAccComps, a.changedComponents),
      ]);
      if (accRead.length > 0) {
        conflictEdges.push({ from: a.name, to: b.name, kind: 'accumulate-read', components: accRead, blocking: true });
        ensureBlocking(a.name, b.name);
      }

      const accMismatchSet = new Set();
      const accUnknownSet = new Set();
      for (const accA of a.accumulates) {
        for (const accB of b.accumulates) {
          if (accA.compName !== accB.compName) continue;
          if (accA.fieldName !== accB.fieldName || accA.opKind !== accB.opKind) {
            accMismatchSet.add(accA.compName);
          } else if (!ACCUMULATE_OPS.has(accA.opKind)) {
            accUnknownSet.add(accA.compName);
          }
        }
      }
      if (accMismatchSet.size > 0) {
        conflictEdges.push({ from: a.name, to: b.name, kind: 'accumulate-mismatch', components: uniqueSorted([...accMismatchSet]), blocking: true });
        ensureBlocking(a.name, b.name);
      }
      if (accUnknownSet.size > 0) {
        conflictEdges.push({ from: a.name, to: b.name, kind: 'accumulate-unknown-op', components: uniqueSorted([...accUnknownSet]), blocking: true });
        ensureBlocking(a.name, b.name);
      }

      const declared = a.declaredConflicts.includes(b.name) || b.declaredConflicts.includes(a.name);
      if (declared && !(blockingPairs.get(a.name)?.has(b.name))) {
        conflictEdges.push({ from: a.name, to: b.name, kind: 'declared', components: [], blocking: true });
        ensureBlocking(a.name, b.name);
      }
    }
  }

  conflictEdges.sort((a, b) =>
    a.from.localeCompare(b.from) || a.to.localeCompare(b.to) || a.kind.localeCompare(b.kind),
  );

  // Build Accumulate<C> channels grouped by (compName, fieldName, opKind)
  const channelMap = new Map();
  for (const sys of systems) {
    for (const acc of sys.accumulates) {
      const key = `${acc.compName}\0${acc.fieldName}\0${acc.opKind}`;
      if (!channelMap.has(key)) {
        const opKnown = ACCUMULATE_OPS.has(acc.opKind);
        channelMap.set(key, {
          component: acc.compName,
          fieldName: acc.fieldName,
          opKind: acc.opKind,
          opKnown,
          systems: [],
          conflictFree: opKnown,
        });
      }
      channelMap.get(key).systems.push(sys.name);
    }
  }
  const accumulateChannels = [...channelMap.values()]
    .map((ch) => ({ ...ch, systems: uniqueSorted(ch.systems) }))
    .sort((a, b) =>
      a.component.localeCompare(b.component) ||
      a.fieldName.localeCompare(b.fieldName) ||
      a.opKind.localeCompare(b.opKind),
    );

  const accumulateEdges = [];
  for (const ch of accumulateChannels) {
    if (!ch.conflictFree) continue;
    for (let i = 0; i < ch.systems.length; i++) {
      for (let j = i + 1; j < ch.systems.length; j++) {
        accumulateEdges.push({
          from: ch.systems[i],
          to: ch.systems[j],
          kind: 'accumulate-parallel',
          component: ch.component,
          fieldName: ch.fieldName,
          opKind: ch.opKind,
          blocking: false,
        });
      }
    }
  }

  return { conflictEdges, blockingPairs, accumulateChannels, accumulateEdges };
}

function scheduleWaves(systems, stageEdges, blockingPairs) {
  const names = systems.map((s) => s.name);
  const inDegree = new Map(names.map((n) => [n, 0]));
  const adj = new Map(names.map((n) => [n, []]));
  const minWave = new Map(names.map((n) => [n, 0]));

  for (const edge of stageEdges) {
    if (!inDegree.has(edge.from) || !inDegree.has(edge.to)) continue;
    const list = adj.get(edge.from);
    if (!list.includes(edge.to)) {
      list.push(edge.to);
      inDegree.set(edge.to, inDegree.get(edge.to) + 1);
    }
  }

  // Deterministic topological order via sorted frontier (Kahn's algorithm)
  const ready = names.filter((n) => inDegree.get(n) === 0).sort();
  const topo = [];
  while (ready.length > 0) {
    const cur = ready.shift();
    topo.push(cur);
    const nexts = adj.get(cur).slice().sort();
    for (const nxt of nexts) {
      inDegree.set(nxt, inDegree.get(nxt) - 1);
      if (inDegree.get(nxt) === 0) {
        ready.push(nxt);
        ready.sort();
      }
    }
  }

  const cycles = [];
  if (topo.length < names.length) {
    const topoSet = new Set(topo);
    const remaining = names.filter((n) => !topoSet.has(n)).sort();
    // Tarjan SCC decomposition so disjoint @stage cycles remain separate entries.
    const indexMap = new Map();
    const lowLink = new Map();
    const onStack = new Set();
    const stack = [];
    let nextIdx = 0;
    const strongConnect = (v) => {
      indexMap.set(v, nextIdx);
      lowLink.set(v, nextIdx);
      nextIdx += 1;
      stack.push(v);
      onStack.add(v);
      const nexts = (adj.get(v) || []).filter((w) => !topoSet.has(w)).sort();
      for (const w of nexts) {
        if (!indexMap.has(w)) {
          strongConnect(w);
          lowLink.set(v, Math.min(lowLink.get(v), lowLink.get(w)));
        } else if (onStack.has(w)) {
          lowLink.set(v, Math.min(lowLink.get(v), indexMap.get(w)));
        }
      }
      if (lowLink.get(v) === indexMap.get(v)) {
        const scc = [];
        while (true) {
          const w = stack.pop();
          onStack.delete(w);
          scc.push(w);
          if (w === v) break;
        }
        scc.sort();
        const selfLoop = scc.length === 1 && (adj.get(scc[0]) || []).includes(scc[0]);
        if (scc.length > 1 || selfLoop) cycles.push(scc);
      }
    };
    for (const r of remaining) {
      if (!indexMap.has(r)) strongConnect(r);
    }
    cycles.sort((a, b) => a[0].localeCompare(b[0]));
    for (const r of remaining) topo.push(r);
  }

  const waves = [];
  const waveOf = new Map();

  for (const sysName of topo) {
    const startWave = minWave.get(sysName) || 0;
    const conflicts = blockingPairs.get(sysName) || new Set();
    let placedIdx = -1;
    for (let w = startWave; w < waves.length; w++) {
      const clashes = waves[w].some((member) => conflicts.has(member));
      if (!clashes) {
        placedIdx = w;
        break;
      }
    }
    if (placedIdx === -1) {
      placedIdx = Math.max(startWave, waves.length);
      while (waves.length <= placedIdx) waves.push([]);
    }
    waves[placedIdx].push(sysName);
    waveOf.set(sysName, placedIdx);
    for (const nxt of adj.get(sysName) || []) {
      const curMin = minWave.get(nxt) || 0;
      if (placedIdx + 1 > curMin) minWave.set(nxt, placedIdx + 1);
    }
  }

  const compactWaves = [];
  const remap = new Map();
  for (const w of waves) {
    if (w.length === 0) continue;
    const newIdx = compactWaves.length;
    w.sort();
    for (const n of w) remap.set(n, newIdx);
    compactWaves.push({ index: newIdx, systems: w });
  }

  return { waves: compactWaves, waveOf: remap, cycles };
}

/**
 * Analyze a `.tmeta` document (1.4.0 / 1.5.0 / 1.6.0) into parallel Waves, conflict edges,
 * `@stage` partial-order edges, and conflict-free `Accumulate<C>` parallel channels.
 * @param {string | object} input
 */
function analyzeStageTopology(input) {
  const { payload } = unwrapTmetaPayload(input);
  const schemaHint = detectSchemaHint(payload);

  const accBySystem = new Map();
  if (Array.isArray(payload.accumulateQueries)) {
    for (const q of payload.accumulateQueries) {
      if (!q || typeof q !== 'object') continue;
      const sysName = typeof q.systemName === 'string' ? q.systemName.trim() : '';
      const compName = typeof q.compName === 'string' ? q.compName.trim() : '';
      const fieldName = typeof q.fieldName === 'string' ? q.fieldName.trim() : '*';
      const rawOp = (typeof q.opKind === 'string' && q.opKind.trim().length > 0)
        ? q.opKind.trim().toLowerCase()
        : 'add';
      if (!sysName || !compName) continue;
      if (!accBySystem.has(sysName)) accBySystem.set(sysName, []);
      accBySystem.get(sysName).push({
        compName,
        fieldName: fieldName || '*',
        opKind: rawOp,
      });
    }
  }

  const systemsByName = new Map();
  const rawQueries = Array.isArray(payload.queries) ? payload.queries : [];
  for (const q of rawQueries) {
    if (!q || typeof q !== 'object') continue;
    const norm = normalizeSystemEntry(q, accBySystem);
    if (norm) systemsByName.set(norm.name, norm);
  }
  for (const [sysName, accList] of accBySystem.entries()) {
    if (!systemsByName.has(sysName)) {
      systemsByName.set(sysName, normalizeSystemEntry({ name: sysName, reads: [], writes: [] }, new Map([[sysName, accList]])));
    }
  }

  const systems = [...systemsByName.values()].sort((a, b) => a.name.localeCompare(b.name));
  const { stages, stageEdges } = collectStageGraph(payload, systemsByName);
  const { conflictEdges, blockingPairs, accumulateChannels, accumulateEdges } = computeConflictsAndAccumulates(systems);
  const { waves, waveOf, cycles } = scheduleWaves(systems, stageEdges, blockingPairs);

  const enrichedSystems = systems.map((sys) => ({
    ...sys,
    wave: waveOf.get(sys.name) ?? 0,
    conflictPeers: uniqueSorted([...(blockingPairs.get(sys.name) || [])]),
  }));

  const maxParallelism = waves.reduce((acc, w) => Math.max(acc, w.systems.length), 0);
  const dodLayouts = Array.isArray(payload.dodLayouts) ? payload.dodLayouts.slice() : [];

  return {
    schemaHint,
    target: payload.target?.target || 'unknown',
    reflectionDigest: payload.reflectionDigest || null,
    systems: enrichedSystems,
    stages,
    waves,
    stageEdges,
    conflictEdges,
    accumulateChannels,
    accumulateEdges,
    cycles,
    dodLayouts,
    summary: {
      totalSystems: enrichedSystems.length,
      totalWaves: waves.length,
      conflictCount: conflictEdges.length,
      stageEdgeCount: stageEdges.length,
      accumulateChannelCount: accumulateChannels.length,
      maxParallelism,
      hasCycles: cycles.length > 0,
    },
  };
}

module.exports = {
  analyzeStageTopology,
  detectSchemaHint,
  unwrapTmetaPayload,
};
