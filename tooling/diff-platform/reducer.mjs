// SPDX-License-Identifier: MIT
// R08 Automatic Minimal-Reproducer Delta Reducer (Core IR + Real R01 TypeScript)
// & Record/Replay Regression Serializer.
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { canonical, sha256 } from '../../compiler/tsfg-identity.mjs';
import { verifyTsfgDialect } from '../../compiler/tsfg-dialect.mjs';
import { compileTsFilesToHir } from '../../compiler/ts-driver.mjs';

/**
 * Automatically reduce a failing `tsfg` dialect program to a 1-minimal reproducer:
 *   Phase 1: Eliminate non-essential operations while keeping SSA validity & preserving `isFailing(candidate)`.
 *   Phase 2: Try returning an earlier SSA register and trimming trailing ops.
 *   Phase 3: Shrink integer constants toward 0 / 1 / -1 while preserving `isFailing(candidate)`.
 */
export async function reduceFailingProgram(inputMod, isFailing) {
  if (!(await isFailing(inputMod))) {
    throw new Error('r08-reducer: input program does not reproduce failure');
  }
  let best = structuredClone(inputMod);
  let steps = 0;

  const tryCandidate = async (cand) => {
    steps++;
    try {
      verifyTsfgDialect(cand);
    } catch {
      return false;
    }
    if (await isFailing(cand)) {
      best = cand;
      return true;
    }
    return false;
  };

  // Phase 1: Try switching tsfg.return to earlier values + dropping dead ops
  let improved = true;
  while (improved) {
    improved = false;
    const fn = best.functions[0];
    const bodyOps = fn.ops;
    const retIdx = bodyOps.length - 1;
    const retOp = bodyOps[retIdx];

    // 1a. Remove any single intermediate op (indices 1..retIdx-1)
    for (let i = retIdx - 1; i >= 1; i--) {
      const cand = structuredClone(best);
      cand.functions[0].ops.splice(i, 1);
      if (await tryCandidate(cand)) {
        improved = true;
        break;
      }
    }
    if (improved) continue;

    // 1b. Replace return operand with an earlier op's result and trim ops after it
    for (let i = 1; i < retIdx; i++) {
      const op = bodyOps[i];
      if (!op.result || op.result === retOp.operands[0]) continue;
      const cand = structuredClone(best);
      cand.functions[0].ops = [...cand.functions[0].ops.slice(0, i + 1), { op: 'tsfg.return', operands: [op.result] }];
      if (await tryCandidate(cand)) {
        improved = true;
        break;
      }
    }
    if (improved) continue;

    // 1c. Shrink i32 constants toward 0 / 1 / -1
    for (let i = 1; i < retIdx; i++) {
      const op = bodyOps[i];
      if (op.op === 'tsfg.const_i32' && op.attrs.value !== 0 && op.attrs.value !== 1 && op.attrs.value !== -1) {
        for (const small of [0, 1, -1]) {
          const cand = structuredClone(best);
          cand.functions[0].ops[i].attrs.value = small;
          if (await tryCandidate(cand)) {
            improved = true;
            break;
          }
        }
        if (improved) break;
      }
    }
  }

  return {
    originalOpCount: inputMod.functions[0].ops.length,
    reduced: best,
    reducedOpCount: best.functions[0].ops.length,
    reductionSteps: steps,
  };
}

/**
 * Automatically delta-reduce a failing real R01 TypeScript source program to a 1-minimal
 * valid TypeScript reproducer (verifying frontend HIR acceptance at each reduction step!).
 */
export async function reduceFailingTsProgram(tsSource, isFailing, opts = {}) {
  const requireValidTs = opts.requireValidTs !== false;
  if (!(await isFailing(tsSource))) {
    throw new Error('r08-ts-reducer: input TypeScript program does not reproduce failure');
  }

  let bestLines = tsSource.split(/\r?\n/);
  const originalLineCount = bestLines.filter((l) => l.trim().length > 0).length;
  let steps = 0;

  const tryLines = async (lines) => {
    const candidate = `${lines.join('\n')}\n`;
    steps++;
    if (requireValidTs) {
      try {
        compileTsFilesToHir([{ path: '/src/main.ts', content: candidate }], {
          rootFile: '/src/main.ts',
          frontend: opts.frontend ?? opts.frontendExe,
        });
      } catch {
        return false;
      }
    }
    if (await isFailing(candidate)) {
      bestLines = lines;
      return true;
    }
    return false;
  };

  // Phase 1: ddmin coarse chunk removal
  let n = 2;
  while (bestLines.length >= 2 && n <= bestLines.length) {
    const chunkSize = Math.ceil(bestLines.length / n);
    let reduced = false;
    for (let i = 0; i < bestLines.length; i += chunkSize) {
      const next = [...bestLines.slice(0, i), ...bestLines.slice(i + chunkSize)];
      if (next.length === 0) continue;
      if (await tryLines(next)) {
        n = Math.max(n - 1, 2);
        reduced = true;
        break;
      }
    }
    if (!reduced) {
      if (n >= bestLines.length) break;
      n = Math.min(bestLines.length, n * 2);
    }
  }

  // Phase 2: 1-minimal single-line elimination + blank-line cleanup
  let improved = true;
  while (improved) {
    improved = false;
    for (let i = bestLines.length - 1; i >= 0; i--) {
      const next = [...bestLines.slice(0, i), ...bestLines.slice(i + 1)];
      if (next.length === 0) continue;
      if (await tryLines(next)) {
        improved = true;
        break;
      }
    }
  }

  // Phase 3: shrink integer literals > 1 toward 0 / 1 / -1
  let bestSource = `${bestLines.join('\n')}\n`;
  if (opts.shrinkLiterals !== false) {
    const matches = [...bestSource.matchAll(/\b(\d{2,})\b/g)];
    for (const m of matches.reverse()) {
      const orig = m[1];
      const idx = m.index;
      for (const small of ['0', '1']) {
        const cand = bestSource.slice(0, idx) + small + bestSource.slice(idx + orig.length);
        steps++;
        let valid = true;
        if (requireValidTs) {
          try {
            compileTsFilesToHir([{ path: '/src/main.ts', content: cand }], {
              rootFile: '/src/main.ts',
              frontend: opts.frontend ?? opts.frontendExe,
            });
          } catch {
            valid = false;
          }
        }
        if (valid && (await isFailing(cand))) {
          bestSource = cand;
          break;
        }
      }
    }
  }

  const reducedLineCount = bestSource.split(/\r?\n/).filter((l) => l.trim().length > 0).length;
  return {
    originalLineCount,
    reducedLineCount,
    reducedSource: bestSource,
    reductionSteps: steps,
  };
}

/**
 * Serialize a minimized failure or verified regression into a canonical record/replay artifact.
 */
export async function recordRegressionArtifact(outPath, { arg0, arg1, category, description, expectedOracle, program, seed }) {
  const record = {
    arg0,
    arg1,
    category,
    description,
    expectedOracle,
    family: 'tsfg.r08-regression',
    program,
    recordHash: '',
    seed,
    version: 1,
  };
  record.recordHash = sha256(canonical({ ...record, recordHash: '' }));
  await mkdir(path.dirname(outPath), { recursive: true });
  await writeFile(outPath, `${canonical(record)}\n`, 'utf8');
  return record;
}

export async function loadRegressionArtifact(filePath) {
  const raw = JSON.parse(await readFile(filePath, 'utf8'));
  const expectedHash = sha256(canonical({ ...raw, recordHash: '' }));
  if (raw.recordHash !== expectedHash) {
    throw new Error(`r08-replay-corrupted: hash mismatch in ${filePath}`);
  }
  verifyTsfgDialect(raw.program);
  return raw;
}

export async function recordTsRegressionArtifact(outPath, { args, category, description, entry, expectedOracle, returnKind, seed, source }) {
  const record = {
    args,
    category,
    description,
    entry,
    expectedOracle,
    family: 'tsfg.r08-ts-regression',
    recordHash: '',
    returnKind,
    seed,
    source,
    version: 1,
  };
  record.recordHash = sha256(canonical({ ...record, recordHash: '' }));
  await mkdir(path.dirname(outPath), { recursive: true });
  await writeFile(outPath, `${canonical(record)}\n`, 'utf8');
  return record;
}

export async function loadTsRegressionArtifact(filePath) {
  const raw = JSON.parse(await readFile(filePath, 'utf8'));
  const expectedHash = sha256(canonical({ ...raw, recordHash: '' }));
  if (raw.recordHash !== expectedHash) {
    throw new Error(`r08-ts-replay-corrupted: hash mismatch in ${filePath}`);
  }
  return raw;
}
