// SPDX-License-Identifier: MIT
// R12 Production Project Build Engine (`tsfgc` project/package workflow):
//   - `tsfg.project.json` manifest loading & strict module resolution (rejects `.js`/`.mjs`/`any`/`eval`)
//   - REAL TypeScript `.ts` compilation through Go Frontend (`--tsfg-hir-v1` + `--program-facts-io-v3`)
//     -> HIR -> C++ MLIR Core IR -> `TSFGR05B` `.tbc` (and optional Windows x64 AOT `.exe`/`.dll` + `.pdb`)
//   - Preserves consumer `.ts` sources untouched (no lossy HIR roundtrip of consumer sources!)
//   - Automatic `@component`/`@system` extraction from `tsfg.hir.v1` / `.ts` source when not overridden
//   - Content-addressed incremental build cache (proven byte-identical to clean build!)
//   - Self-contained `.tpkg` archive containing compiled `.tbc`, `.tmeta`, `.tsfgabi`, `.d.ts`,
//     verified `tsfg.hir.v1` concrete HIR, AND verified `tsfg.hir.v1` generic HIR templates so downstream
//     projects can import, instantiate generics from, and link against a `.tpkg` completely detached
//     AFTER the original `.ts` source files are deleted!
//   - Integrated Zig `extern` ABI binding generation (`r04-bindgen.mjs`)
import { spawnSync } from 'node:child_process';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { canonical, contractSetId, sha256, WINDOWS_X64_TARGET } from '../compiler/r04-identity.mjs';
import { emitAbiArtifact, validateAbiArtifact } from '../compiler/r04-abi.mjs';
import { generateTsDeclarations, generateZigBindings } from '../compiler/r04-bindgen.mjs';
import { validateTmetaArtifact } from '../compiler/r04-protocols.mjs';
import { compileTsFilesToCoreAndR05 } from '../compiler/r05-ts-driver.mjs';
import { compileTsToWindowsAot } from '../compiler/tsfg-aot-driver.mjs';
import { resolveFrontendExe } from '../compiler/tsfg-paths.mjs';
import {
  analyzeQueryConflictGraph,
  compileComponentSchemas,
  emitEcsTmeta,
  extractEcsFromTsSource,
} from '../compiler/r10-ecs-query-compiler.mjs';
import { encodeDialectToR05Bytecode } from './diff-platform/r08-generator.mjs';

const FORBIDDEN_SOURCE_PATTERNS = [
  { code: 'r02b-forbid-any', re: /:\s*any\b|\bas\s+any\b/, msg: '`any` type is forbidden in tsfg' },
  { code: 'r02b-forbid-eval', re: /\beval\s*\(|new\s+Function\s*\(/, msg: 'dynamic eval/Function is forbidden in tsfg' },
  { code: 'r02b-forbid-js-import', re: /from\s+['"][^'"]+\.(?:m?js|cjs)['"]/, msg: 'JS module imports are forbidden in tsfg' },
  { code: 'r02b-forbid-proxy', re: /\bnew\s+Proxy\s*\(/, msg: 'Proxy is forbidden in tsfg' },
];

const FORBIDDEN_GENERIC_TYPE_ARGS = new Set(['any', 'unknown', 'Function', 'Object', 'object']);

const PRIMITIVE_SCALAR_TYPES = new Set([
  'i8', 'i16', 'i32', 'i64', 'isize',
  'u8', 'u16', 'u32', 'u64', 'usize',
  'f16', 'f32', 'f64', 'number',
  'bool', 'boolean', 'string', 'void', 'undefined', 'null',
]);

const INT_SCALAR_TYPES = new Set([
  'i8', 'i16', 'i32', 'i64', 'isize',
  'u8', 'u16', 'u32', 'u64', 'usize',
]);

const FLOAT_SCALAR_TYPES = new Set(['f16', 'f32', 'f64', 'number']);

export function checkSourceTsfgCompliance(filePath, sourceText) {
  if (/\.(?:m?js|cjs)$/i.test(filePath)) {
    return [{ code: 'r02b-forbid-js-file', file: filePath, line: 0, message: 'JS files are forbidden in tsfg' }];
  }
  const diags = [];
  const lines = sourceText.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    for (const rule of FORBIDDEN_SOURCE_PATTERNS) {
      if (rule.re.test(lines[i])) {
        diags.push({ code: rule.code, file: filePath, line: i, message: rule.msg });
      }
    }
  }
  return diags;
}

// ============================================================================
// Comment/String-Aware Balanced TypeScript Lexer & Declaration Scanner
// ============================================================================
function skipStringOrComment(text, pos) {
  const n = text.length;
  const ch = text[pos];
  if (ch === '/' && text[pos + 1] === '/') {
    let i = pos + 2;
    while (i < n && text[i] !== '\n') i += 1;
    return i;
  }
  if (ch === '/' && text[pos + 1] === '*') {
    let i = pos + 2;
    while (i + 1 < n && !(text[i] === '*' && text[i + 1] === '/')) i += 1;
    return Math.min(i + 2, n);
  }
  if (ch === '"' || ch === "'" || ch === '`') {
    const q = ch;
    let i = pos + 1;
    while (i < n) {
      if (text[i] === '\\') {
        i += 2;
        continue;
      }
      if (text[i] === q) return i + 1;
      i += 1;
    }
    return n;
  }
  return pos;
}

function skipWsAndComments(text, pos) {
  const n = text.length;
  let i = pos;
  while (i < n) {
    if (/\s/.test(text[i])) {
      i += 1;
      continue;
    }
    if (text[i] === '/' && (text[i + 1] === '/' || text[i + 1] === '*')) {
      i = skipStringOrComment(text, i);
      continue;
    }
    break;
  }
  return i;
}

function readIdentAt(text, pos) {
  const m = text.slice(pos).match(/^[A-Za-z_$]\w*/);
  if (!m) return null;
  return { value: m[0], start: pos, end: pos + m[0].length };
}

/**
 * Scan balanced delimiter pair (`<...>`, `(...)`, `{...}`, `[...]`) starting at `openPos`,
 * skipping strings/comments and ignoring `=>` arrows inside angle-bracket type lists.
 */
function readBalanced(text, openPos, openCh, closeCh) {
  if (text[openPos] !== openCh) return null;
  const n = text.length;
  let depth = 1;
  let i = openPos + 1;
  while (i < n && depth > 0) {
    const skipped = skipStringOrComment(text, i);
    if (skipped !== i) {
      i = skipped;
      continue;
    }
    const ch = text[i];
    if (openCh === '<' && ch === '=' && text[i + 1] === '>') {
      i += 2;
      continue;
    }
    if (ch === openCh) depth += 1;
    else if (ch === closeCh) depth -= 1;
    i += 1;
  }
  if (depth !== 0) return null;
  return {
    inner: text.slice(openPos + 1, i - 1),
    start: openPos,
    end: i,
  };
}

function splitTopLevelBy(str, sepChar) {
  const parts = [];
  let angle = 0;
  let paren = 0;
  let bracket = 0;
  let brace = 0;
  let start = 0;
  for (let i = 0; i < str.length; i++) {
    const skipped = skipStringOrComment(str, i);
    if (skipped !== i) {
      i = skipped - 1;
      continue;
    }
    const ch = str[i];
    if (ch === '=' && str[i + 1] === '>') {
      i += 1;
      continue;
    }
    if (ch === '<') angle += 1;
    else if (ch === '>' && angle > 0) angle -= 1;
    else if (ch === '(') paren += 1;
    else if (ch === ')' && paren > 0) paren -= 1;
    else if (ch === '[') bracket += 1;
    else if (ch === ']' && bracket > 0) bracket -= 1;
    else if (ch === '{') brace += 1;
    else if (ch === '}' && brace > 0) brace -= 1;
    else if (ch === sepChar && angle === 0 && paren === 0 && bracket === 0 && brace === 0) {
      parts.push(str.slice(start, i).trim());
      start = i + 1;
    }
  }
  const tail = str.slice(start).trim();
  if (tail || parts.length > 0) parts.push(tail);
  return parts.filter((p) => p.length > 0);
}

function splitTopLevelCommas(str) {
  return splitTopLevelBy(str, ',');
}

function findTopLevelChar(str, targetChar) {
  let angle = 0;
  let paren = 0;
  let bracket = 0;
  let brace = 0;
  for (let i = 0; i < str.length; i++) {
    const skipped = skipStringOrComment(str, i);
    if (skipped !== i) {
      i = skipped - 1;
      continue;
    }
    const ch = str[i];
    if (ch === '=' && str[i + 1] === '>') {
      i += 1;
      continue;
    }
    if (ch === '<') angle += 1;
    else if (ch === '>' && angle > 0) angle -= 1;
    else if (ch === '(') paren += 1;
    else if (ch === ')' && paren > 0) paren -= 1;
    else if (ch === '[') bracket += 1;
    else if (ch === ']' && bracket > 0) bracket -= 1;
    else if (ch === '{') brace += 1;
    else if (ch === '}' && brace > 0) brace -= 1;
    else if (ch === targetChar && angle === 0 && paren === 0 && bracket === 0 && brace === 0) {
      return i;
    }
  }
  return -1;
}

function parseTypeParamList(raw) {
  return splitTopLevelCommas(raw).map((tp) => {
    const id = readIdentAt(tp, 0);
    if (!id) return { name: tp.trim(), constraint: null };
    let pos = skipWsAndComments(tp, id.end);
    let constraint = null;
    const kw = readIdentAt(tp, pos);
    if (kw && kw.value === 'extends') {
      pos = skipWsAndComments(tp, kw.end);
      const eqIdx = findTopLevelChar(tp.slice(pos), '=');
      constraint = (eqIdx >= 0 ? tp.slice(pos, pos + eqIdx) : tp.slice(pos)).trim();
    }
    return { name: id.value, constraint };
  });
}

function parseDeclParams(raw) {
  return splitTopLevelCommas(raw)
    .map((p) => {
      const cleaned = p.replace(/^(?:public|private|protected|readonly)\s+/g, '').trim();
      const eqIdx = findTopLevelChar(cleaned, '=');
      const withoutDefault = (eqIdx >= 0 ? cleaned.slice(0, eqIdx) : cleaned).trim();
      const colon = findTopLevelChar(withoutDefault, ':');
      if (colon < 0) return { name: withoutDefault.replace(/\?$/, '').trim(), type: 'i32' };
      return {
        name: withoutDefault.slice(0, colon).trim().replace(/\?$/, ''),
        type: withoutDefault.slice(colon + 1).trim(),
      };
    })
    .filter((p) => p.name && p.name !== 'this');
}

function parseClassBodyMembers(bodyText) {
  const fields = [];
  let ctorParams = [];
  const methods = [];
  const n = bodyText.length;
  let i = 0;

  while (i < n) {
    i = skipWsAndComments(bodyText, i);
    if (i >= n) break;
    if (bodyText[i] === ';') {
      i += 1;
      continue;
    }
    // Skip decorators on members
    if (bodyText[i] === '@') {
      i += 1;
      const dId = readIdentAt(bodyText, i);
      if (dId) i = dId.end;
      const ws = skipWsAndComments(bodyText, i);
      if (bodyText[ws] === '(') {
        const callB = readBalanced(bodyText, ws, '(', ')');
        if (callB) i = callB.end;
      }
      continue;
    }
    // Read leading modifiers
    const mods = new Set();
    let id = readIdentAt(bodyText, i);
    while (id && ['public', 'private', 'protected', 'readonly', 'static', 'override', 'abstract', 'get', 'set'].includes(id.value)) {
      const after = skipWsAndComments(bodyText, id.end);
      // If followed by `(` or `:` or `=` or `;`, this identifier is actually the member name!
      if (bodyText[after] === '(' || bodyText[after] === ':' || bodyText[after] === '=' || bodyText[after] === ';') {
        break;
      }
      mods.add(id.value);
      i = after;
      id = readIdentAt(bodyText, i);
    }
    if (!id) {
      i += 1;
      continue;
    }
    const memberName = id.value;
    i = skipWsAndComments(bodyText, id.end);

    // Optional generic method type params
    if (bodyText[i] === '<') {
      const tp = readBalanced(bodyText, i, '<', '>');
      if (tp) i = skipWsAndComments(bodyText, tp.end);
    }

    if (bodyText[i] === '(') {
      const paren = readBalanced(bodyText, i, '(', ')');
      if (!paren) break;
      i = skipWsAndComments(bodyText, paren.end);
      let retType = 'void';
      if (bodyText[i] === ':') {
        i = skipWsAndComments(bodyText, i + 1);
        const retStart = i;
        let angle = 0;
        let par = 0;
        let brk = 0;
        while (i < n) {
          const sk = skipStringOrComment(bodyText, i);
          if (sk !== i) { i = sk; continue; }
          if (bodyText[i] === '=' && bodyText[i + 1] === '>') { i += 2; continue; }
          if (bodyText[i] === '<') angle += 1;
          else if (bodyText[i] === '>' && angle > 0) angle -= 1;
          else if (bodyText[i] === '(') par += 1;
          else if (bodyText[i] === ')' && par > 0) par -= 1;
          else if (bodyText[i] === '[') brk += 1;
          else if (bodyText[i] === ']' && brk > 0) brk -= 1;
          else if ((bodyText[i] === '{' || bodyText[i] === ';') && angle === 0 && par === 0 && brk === 0) break;
          i += 1;
        }
        retType = bodyText.slice(retStart, i).trim() || 'void';
      }
      if (bodyText[i] === '{') {
        const mb = readBalanced(bodyText, i, '{', '}');
        if (!mb) break;
        i = mb.end;
      } else if (bodyText[i] === ';') {
        i += 1;
      }
      if (memberName === 'constructor') {
        ctorParams = parseDeclParams(paren.inner);
      } else if (!mods.has('static') && !mods.has('get') && !mods.has('set')) {
        methods.push({ name: memberName, params: parseDeclParams(paren.inner), returnType: retType });
      }
      continue;
    }

    // Field declaration
    if (bodyText[i] === '?' || bodyText[i] === '!') {
      i = skipWsAndComments(bodyText, i + 1);
    }
    let fieldType = 'i32';
    if (bodyText[i] === ':') {
      i = skipWsAndComments(bodyText, i + 1);
      const tStart = i;
      let angle = 0;
      let par = 0;
      let brk = 0;
      let brc = 0;
      while (i < n) {
        const sk = skipStringOrComment(bodyText, i);
        if (sk !== i) { i = sk; continue; }
        if (bodyText[i] === '=' && bodyText[i + 1] === '>') { i += 2; continue; }
        if (bodyText[i] === '<') angle += 1;
        else if (bodyText[i] === '>' && angle > 0) angle -= 1;
        else if (bodyText[i] === '(') par += 1;
        else if (bodyText[i] === ')' && par > 0) par -= 1;
        else if (bodyText[i] === '[') brk += 1;
        else if (bodyText[i] === ']' && brk > 0) brk -= 1;
        else if (bodyText[i] === '{') brc += 1;
        else if (bodyText[i] === '}' && brc > 0) brc -= 1;
        else if ((bodyText[i] === '=' || bodyText[i] === ';') && angle === 0 && par === 0 && brk === 0 && brc === 0) break;
        i += 1;
      }
      fieldType = bodyText.slice(tStart, i).trim() || 'i32';
    }
    if (bodyText[i] === '=') {
      i += 1;
      let par = 0;
      let brk = 0;
      let brc = 0;
      while (i < n) {
        const sk = skipStringOrComment(bodyText, i);
        if (sk !== i) { i = sk; continue; }
        if (bodyText[i] === '(') par += 1;
        else if (bodyText[i] === ')' && par > 0) par -= 1;
        else if (bodyText[i] === '[') brk += 1;
        else if (bodyText[i] === ']' && brk > 0) brk -= 1;
        else if (bodyText[i] === '{') brc += 1;
        else if (bodyText[i] === '}' && brc > 0) brc -= 1;
        else if (bodyText[i] === ';' && par === 0 && brk === 0 && brc === 0) break;
        i += 1;
      }
    }
    if (bodyText[i] === ';') i += 1;
    if (!mods.has('static')) {
      fields.push({ name: memberName, type: fieldType });
    }
  }
  return { fields, ctorParams, methods };
}

/**
 * Balanced AST-level top-level TypeScript declaration scanner (ZERO regex scraping!).
 * Accurately parses nested `<...>` constraints, `extends`/`implements` clauses, generic & concrete
 * functions/classes/interfaces, and exact source span ranges.
 */
function scanTopLevelDecls(sourceText, moduleRel) {
  const decls = [];
  const n = sourceText.length;
  let i = 0;
  let braceDepth = 0;

  while (i < n) {
    i = skipWsAndComments(sourceText, i);
    if (i >= n) break;
    const ch = sourceText[i];
    if (ch === '{') {
      braceDepth += 1;
      i += 1;
      continue;
    }
    if (ch === '}') {
      braceDepth = Math.max(0, braceDepth - 1);
      i += 1;
      continue;
    }
    if (braceDepth !== 0) {
      const sk = skipStringOrComment(sourceText, i);
      i = sk !== i ? sk : i + 1;
      continue;
    }

    const stmtStart = i;
    // Consume leading decorators (`@component`, `@value`, `@system`, `@gpu_kernel`, ...)
    const decorators = [];
    while (i < n && sourceText[i] === '@') {
      const decStart = i;
      i += 1;
      const dId = readIdentAt(sourceText, i);
      if (!dId) break;
      i = dId.end;
      const ws = skipWsAndComments(sourceText, i);
      if (sourceText[ws] === '(') {
        const cb = readBalanced(sourceText, ws, '(', ')');
        if (cb) i = cb.end;
      }
      decorators.push(sourceText.slice(decStart, i).trim());
      i = skipWsAndComments(sourceText, i);
    }

    let exported = false;
    let kw = readIdentAt(sourceText, i);
    if (kw && kw.value === 'export') {
      exported = true;
      i = skipWsAndComments(sourceText, kw.end);
      kw = readIdentAt(sourceText, i);
      if (kw && kw.value === 'default') {
        i = skipWsAndComments(sourceText, kw.end);
        kw = readIdentAt(sourceText, i);
      }
    }

    if (kw && kw.value === 'function') {
      i = skipWsAndComments(sourceText, kw.end);
      const nameId = readIdentAt(sourceText, i);
      if (!nameId) {
        i += 1;
        continue;
      }
      i = skipWsAndComments(sourceText, nameId.end);
      let typeParams = [];
      if (sourceText[i] === '<') {
        const tpBal = readBalanced(sourceText, i, '<', '>');
        if (!tpBal) { i += 1; continue; }
        typeParams = parseTypeParamList(tpBal.inner);
        i = skipWsAndComments(sourceText, tpBal.end);
      }
      if (sourceText[i] !== '(') {
        i += 1;
        continue;
      }
      const pBal = readBalanced(sourceText, i, '(', ')');
      if (!pBal) { i += 1; continue; }
      const params = parseDeclParams(pBal.inner);
      i = skipWsAndComments(sourceText, pBal.end);
      let returnType = 'void';
      if (sourceText[i] === ':') {
        i = skipWsAndComments(sourceText, i + 1);
        const rStart = i;
        let ang = 0;
        let par = 0;
        let brk = 0;
        while (i < n) {
          const sk = skipStringOrComment(sourceText, i);
          if (sk !== i) { i = sk; continue; }
          if (sourceText[i] === '=' && sourceText[i + 1] === '>') { i += 2; continue; }
          if (sourceText[i] === '<') ang += 1;
          else if (sourceText[i] === '>' && ang > 0) ang -= 1;
          else if (sourceText[i] === '(') par += 1;
          else if (sourceText[i] === ')' && par > 0) par -= 1;
          else if (sourceText[i] === '[') brk += 1;
          else if (sourceText[i] === ']' && brk > 0) brk -= 1;
          else if ((sourceText[i] === '{' || sourceText[i] === ';') && ang === 0 && par === 0 && brk === 0) break;
          i += 1;
        }
        returnType = sourceText.slice(rStart, i).trim() || 'void';
      }
      if (sourceText[i] === '{') {
        const bBal = readBalanced(sourceText, i, '{', '}');
        if (!bBal) { i += 1; continue; }
        decls.push({
          kind: 'function',
          name: nameId.value,
          exported,
          decorators,
          moduleRel,
          typeParams,
          params,
          returnType,
          declStart: stmtStart,
          declEnd: bBal.end,
        });
        i = bBal.end;
        continue;
      }
      if (sourceText[i] === ';') i += 1;
      continue;
    }

    if (kw && (kw.value === 'class' || kw.value === 'interface')) {
      const declKind = kw.value;
      i = skipWsAndComments(sourceText, kw.end);
      const nameId = readIdentAt(sourceText, i);
      if (!nameId) {
        i += 1;
        continue;
      }
      i = skipWsAndComments(sourceText, nameId.end);
      let typeParams = [];
      if (sourceText[i] === '<') {
        const tpBal = readBalanced(sourceText, i, '<', '>');
        if (!tpBal) { i += 1; continue; }
        typeParams = parseTypeParamList(tpBal.inner);
        i = skipWsAndComments(sourceText, tpBal.end);
      }
      // Scan optional `extends ...` and `implements ...` up to top-level `{`
      const heritageStart = i;
      let ang = 0;
      let par = 0;
      while (i < n) {
        const sk = skipStringOrComment(sourceText, i);
        if (sk !== i) { i = sk; continue; }
        if (sourceText[i] === '<') ang += 1;
        else if (sourceText[i] === '>' && ang > 0) ang -= 1;
        else if (sourceText[i] === '(') par += 1;
        else if (sourceText[i] === ')' && par > 0) par -= 1;
        else if (sourceText[i] === '{' && ang === 0 && par === 0) break;
        i += 1;
      }
      const heritage = sourceText.slice(heritageStart, i).trim();
      if (sourceText[i] === '{') {
        const bBal = readBalanced(sourceText, i, '{', '}');
        if (!bBal) { i += 1; continue; }
        const parsedBody = parseClassBodyMembers(bBal.inner);
        decls.push({
          kind: declKind,
          name: nameId.value,
          exported,
          decorators,
          moduleRel,
          typeParams,
          heritage,
          fields: parsedBody.fields,
          ctorParams: parsedBody.ctorParams,
          methods: parsedBody.methods,
          declStart: stmtStart,
          declEnd: bBal.end,
        });
        i = bBal.end;
        continue;
      }
      continue;
    }

    // Advance past any other top-level token cleanly
    const sk = skipStringOrComment(sourceText, i);
    if (sk !== i) {
      i = sk;
    } else if (kw) {
      i = kw.end;
    } else {
      i += 1;
    }
  }
  return decls;
}

function extractConcreteExportedFunctions(sourceText, moduleRel = 'main.ts') {
  const decls = scanTopLevelDecls(sourceText, moduleRel);
  return [...new Set(
    decls
      .filter((d) => d.kind === 'function' && d.exported && d.typeParams.length === 0)
      .map((d) => d.name),
  )].sort();
}

function findExportedGenericDecls(sources) {
  const decls = [];
  for (const s of sources) {
    for (const d of scanTopLevelDecls(s.text, s.rel)) {
      if ((d.kind === 'function' || d.kind === 'class') && d.exported && d.typeParams.length > 0) {
        decls.push(d);
      }
    }
  }
  return decls;
}

/**
 * Compile TypeScript source files directly through `tsfg-frontend.exe --tsfg-hir-v1`
 * to produce a verified canonical `tsfg.hir.v1` program.
 */
export function compileSourcesToTsfgHirV1(files, opts = {}) {
  const frontendExe = resolveFrontendExe(opts.frontendExe);
  const rootFile = opts.rootFile ?? files[0].path;
  const req = {
    rootFile,
    files: files.map((f) => ({ path: f.path, content: f.content })),
    target: WINDOWS_X64_TARGET.target,
  };
  const res = spawnSync(frontendExe, ['--tsfg-hir-v1'], {
    input: JSON.stringify(req) + '\n',
    windowsHide: true,
    maxBuffer: 64 * 1024 * 1024,
    encoding: 'utf8',
  });
  if (res.error) {
    throw new Error(`r12-hir-frontend-spawn: ${res.error.message}`);
  }
  const stdout = (res.stdout ?? '').trim();
  if (!stdout) {
    throw new Error(`r12-hir-frontend-empty: exit=${res.status} stderr=${(res.stderr ?? '').trim()}`);
  }
  return JSON.parse(stdout);
}

function deepReplaceStrings(value, replacer) {
  if (typeof value === 'string') return replacer(value);
  if (Array.isArray(value)) return value.map((item) => deepReplaceStrings(item, replacer));
  if (value && typeof value === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      out[k] = deepReplaceStrings(v, replacer);
    }
    return out;
  }
  return value;
}

/**
 * Token-aware substitution of type parameter names inside a TypeScript type string
 * (e.g. `Box<T>` with `{ T: '__TsfgTP_0' }` -> `Box<__TsfgTP_0>`).
 */
function substituteTypeIdentifiers(typeStr, substMap) {
  if (!typeStr) return typeStr;
  let out = '';
  let i = 0;
  const n = typeStr.length;
  while (i < n) {
    const sk = skipStringOrComment(typeStr, i);
    if (sk !== i) {
      out += typeStr.slice(i, sk);
      i = sk;
      continue;
    }
    const id = readIdentAt(typeStr, i);
    if (id) {
      out += substMap.has(id.value) ? substMap.get(id.value) : id.value;
      i = id.end;
      continue;
    }
    out += typeStr[i];
    i += 1;
  }
  return out;
}

function typeStrMentionsAny(typeStr, nameSet) {
  if (!typeStr || nameSet.size === 0) return false;
  let i = 0;
  while (i < typeStr.length) {
    const id = readIdentAt(typeStr, i);
    if (id) {
      if (nameSet.has(id.value)) return true;
      i = id.end;
    } else {
      i += 1;
    }
  }
  return false;
}

function parseGenericTypeApp(typeStr) {
  const s = String(typeStr ?? '').trim();
  const id = readIdentAt(s, 0);
  if (!id) return null;
  const restStart = skipWsAndComments(s, id.end);
  if (restStart >= s.length) {
    return { base: id.value, typeArgs: [] };
  }
  if (s[restStart] === '<') {
    const bal = readBalanced(s, restStart, '<', '>');
    if (bal && skipWsAndComments(s, bal.end) >= s.length) {
      return { base: id.value, typeArgs: splitTopLevelCommas(bal.inner) };
    }
  }
  return null;
}

function primitiveDefaultExpr(ty) {
  if (INT_SCALAR_TYPES.has(ty)) return `(0 as ${ty})`;
  if (ty === 'f16' || ty === 'f32' || ty === 'f64') return `(0.0 as ${ty})`;
  if (ty === 'number') return '0.0';
  if (ty === 'bool' || ty === 'boolean') return 'false';
  if (ty === 'string') return '""';
  if (ty === 'void' || ty === 'undefined') return 'undefined';
  if (ty === 'null') return 'null';
  return null;
}

/**
 * Recursively synthesize a strictly typed probe expression for ANY tsfg type:
 * - Primitive scalars (`i32` -> `(0 as i32)`, `f32` -> `(0.0 as f32)`, `bool` -> `false`, `string` -> `""`)
 * - Sentinel nominal classes (`__TsfgTP_0` -> `new __TsfgTP_0()`)
 * - Nested generic / concrete classes (`Box<T>` -> `new Box<__TsfgTP_0>(new __TsfgTP_0())`)
 * - Arrays, Maps, Sets, Tuples, Unions
 */
function defaultExprForType(rawType, tpToSentinel, classDeclMap, ifaceDeclMap, seen = new Set()) {
  const substituted = substituteTypeIdentifiers(String(rawType ?? 'i32').trim(), tpToSentinel).trim();
  const prim = primitiveDefaultExpr(substituted);
  if (prim !== null) return prim;

  // Union `A | B` -> synthesize first non-nullish arm
  const unionArms = splitTopLevelBy(substituted, '|');
  if (unionArms.length > 1) {
    const nonNull = unionArms.find((a) => a !== 'undefined' && a !== 'null') ?? unionArms[0];
    return defaultExprForType(nonNull, new Map(), classDeclMap, ifaceDeclMap, seen);
  }

  // Tuple `[A, B]`
  if (substituted.startsWith('[') && substituted.endsWith(']')) {
    const elems = splitTopLevelCommas(substituted.slice(1, -1));
    return `[${elems.map((e) => defaultExprForType(e, new Map(), classDeclMap, ifaceDeclMap, seen)).join(', ')}]`;
  }

  // Array shorthand `T[]`
  if (substituted.endsWith('[]')) {
    return `([] as ${substituted})`;
  }

  // Generic or nominal application `Base<A, B>` / `Base`
  const app = parseGenericTypeApp(substituted);
  if (app) {
    if (app.base === 'Array' || app.base === 'ReadonlyArray') {
      return `([] as ${substituted})`;
    }
    if (app.base === 'Map') {
      return `new Map<${app.typeArgs.join(', ')}>()`;
    }
    if (app.base === 'Set') {
      return `new Set<${app.typeArgs.join(', ')}>()`;
    }
    if (app.base.startsWith('__TsfgTP_')) {
      return `new ${app.base}()`;
    }
    if (classDeclMap.has(app.base) && !seen.has(substituted)) {
      const nextSeen = new Set(seen);
      nextSeen.add(substituted);
      const cls = classDeclMap.get(app.base);
      const localSubst = new Map();
      for (let i = 0; i < (cls.typeParams?.length ?? 0) && i < app.typeArgs.length; i++) {
        localSubst.set(cls.typeParams[i].name, app.typeArgs[i]);
      }
      const ctorArgs = (cls.ctorParams ?? []).map((p) => {
        const concreteParamType = substituteTypeIdentifiers(p.type, localSubst);
        return defaultExprForType(concreteParamType, new Map(), classDeclMap, ifaceDeclMap, nextSeen);
      });
      const tArgsStr = app.typeArgs.length > 0 ? `<${app.typeArgs.join(', ')}>` : '';
      return `new ${app.base}${tArgsStr}(${ctorArgs.join(', ')})`;
    }
    if (ifaceDeclMap.has(app.base) && !seen.has(substituted)) {
      const nextSeen = new Set(seen);
      nextSeen.add(substituted);
      const iface = ifaceDeclMap.get(app.base);
      const localSubst = new Map();
      for (let i = 0; i < (iface.typeParams?.length ?? 0) && i < app.typeArgs.length; i++) {
        localSubst.set(iface.typeParams[i].name, app.typeArgs[i]);
      }
      const fieldAssigns = (iface.fields ?? []).map((f) => {
        const ft = substituteTypeIdentifiers(f.type, localSubst);
        return `${f.name}: ${defaultExprForType(ft, new Map(), classDeclMap, ifaceDeclMap, nextSeen)}`;
      });
      return `({ ${fieldAssigns.join(', ')} } as ${substituted})`;
    }
    // Fallback for any other concrete nominal class
    const tArgsStr = app.typeArgs.length > 0 ? `<${app.typeArgs.join(', ')}>` : '';
    return `new ${app.base}${tArgsStr}()`;
  }

  return '(0 as i32)';
}

function parameterizeDeclType(declType, tpNameSet) {
  const map = new Map();
  for (const name of tpNameSet) map.set(name, `$TP:${name}`);
  return substituteTypeIdentifiers(declType, map);
}

/**
 * Extract verified `tsfg.hir.v1` Generic HIR Templates for every exported generic function & class
 * in `sources` by instantiating probe specializations through the official Go `tsfg-frontend.exe --tsfg-hir-v1`
 * and abstracting sentinel nominal types & declared generic parameter types back into canonical `$TP:<ParamName>`!
 *
 * Guarantees:
 * - Scalar constraints (`<T extends i32>`, `<T extends f32>`, `<T extends string>`, etc.) NEVER emit `new i32()`
 *   and NEVER corrupt concrete scalar types inside the function/class body into `$TP:T`!
 * - Nested generic parameters (`unbox<T>(b: Box<T>): T`) recursively synthesize `new Box<__TsfgTP_0>(...)`
 *   and abstract the monomorphized nominal `Box__...` type back to `Box<$TP:T>`!
 */
export function extractGenericHirTemplates(sources, opts = {}) {
  const allDecls = [];
  const classDeclMap = new Map();
  const ifaceDeclMap = new Map();
  const exportsByMod = new Map();

  for (const s of sources) {
    const fileDecls = scanTopLevelDecls(s.text, s.rel);
    const modExports = new Set();
    for (const d of fileDecls) {
      allDecls.push(d);
      if (d.kind === 'class') classDeclMap.set(d.name, d);
      if (d.kind === 'interface') ifaceDeclMap.set(d.name, d);
      if (d.exported) modExports.add(d.name);
    }
    exportsByMod.set(s.rel, [...modExports].sort());
  }

  const decls = allDecls.filter((d) => (d.kind === 'function' || d.kind === 'class') && d.exported && d.typeParams.length > 0);
  if (decls.length === 0) return [];

  const templates = [];
  const baseFiles = sources.map((s) => ({
    path: `/src/${s.rel.replace(/\\/g, '/')}`,
    content: s.text,
  }));

  for (const decl of decls) {
    const tpToSentinel = new Map();
    const sentinelTypeIdToParam = new Map(); // ONLY unique synthetic sentinel classes (NEVER primitive scalars!)
    const scalarConstrainedParams = new Set();
    const allTpNames = new Set(decl.typeParams.map((tp) => tp.name));
    const sentinelClassDecls = [];

    for (let i = 0; i < decl.typeParams.length; i++) {
      const tp = decl.typeParams[i];
      if (tp.constraint && PRIMITIVE_SCALAR_TYPES.has(tp.constraint)) {
        // Scalar constraint: probe with the scalar type, NEVER put scalar into sentinelTypeIdToParam!
        tpToSentinel.set(tp.name, tp.constraint);
        scalarConstrainedParams.add(tp.name);
      } else {
        const sName = `__TsfgTP_${i}`;
        if (tp.constraint) {
          const cApp = parseGenericTypeApp(tp.constraint);
          if (cApp && classDeclMap.has(cApp.base)) {
            const baseCls = classDeclMap.get(cApp.base);
            const localSubst = new Map();
            for (let j = 0; j < (baseCls.typeParams?.length ?? 0) && j < cApp.typeArgs.length; j++) {
              localSubst.set(baseCls.typeParams[j].name, cApp.typeArgs[j]);
            }
            const superArgs = (baseCls.ctorParams ?? []).map((p) =>
              defaultExprForType(substituteTypeIdentifiers(p.type, localSubst), tpToSentinel, classDeclMap, ifaceDeclMap),
            );
            sentinelClassDecls.push(`class ${sName} extends ${tp.constraint} { _tp_tag: i32 = ${i}; constructor() { super(${superArgs.join(', ')}); } }`);
          } else if (cApp && ifaceDeclMap.has(cApp.base)) {
            const baseIface = ifaceDeclMap.get(cApp.base);
            const localSubst = new Map();
            for (let j = 0; j < (baseIface.typeParams?.length ?? 0) && j < cApp.typeArgs.length; j++) {
              localSubst.set(baseIface.typeParams[j].name, cApp.typeArgs[j]);
            }
            const fLines = (baseIface.fields ?? []).map((f) => {
              const ft = substituteTypeIdentifiers(f.type, localSubst);
              return `  ${f.name}: ${ft} = ${defaultExprForType(ft, tpToSentinel, classDeclMap, ifaceDeclMap)};`;
            });
            sentinelClassDecls.push(`class ${sName} implements ${tp.constraint} {\n  _tp_tag: i32 = ${i};\n${fLines.join('\n')}\n}`);
          } else {
            sentinelClassDecls.push(`class ${sName} { _tp_tag: i32 = ${i}; }`);
          }
        } else {
          sentinelClassDecls.push(`class ${sName} { _tp_tag: i32 = ${i}; }`);
        }
        tpToSentinel.set(tp.name, sName);
        sentinelTypeIdToParam.set(`type:/src/__tpkg_probe.ts:${sName}`, `$TP:${tp.name}`);
        sentinelTypeIdToParam.set(sName, `$TP:${tp.name}`);
      }
    }

    // Import ALL exported symbols from every source module so nested generic parameter types (e.g. `Box<T>`) are in scope
    const probeImportLines = [];
    const importedNames = new Set();
    for (const s of sources) {
      const modExp = (exportsByMod.get(s.rel) ?? []).filter((nm) => !importedNames.has(nm));
      if (modExp.length === 0) continue;
      for (const nm of modExp) importedNames.add(nm);
      const relSpec = `./${s.rel.replace(/\\/g, '/').replace(/\.ts$/, '')}`;
      probeImportLines.push(`import { ${modExp.join(', ')} } from ${JSON.stringify(relSpec)};`);
    }

    const typeArgList = decl.typeParams.map((tp) => tpToSentinel.get(tp.name)).join(', ');
    const probeLines = [
      ...probeImportLines,
      ...sentinelClassDecls,
      `export function __probe_entry(): void {`,
    ];

    if (decl.kind === 'function') {
      const argExprs = decl.params.map((p) => defaultExprForType(p.type, tpToSentinel, classDeclMap, ifaceDeclMap));
      if (decl.returnType === 'void') {
        probeLines.push(`  ${decl.name}<${typeArgList}>(${argExprs.join(', ')});`);
      } else {
        probeLines.push(`  const __r = ${decl.name}<${typeArgList}>(${argExprs.join(', ')});`);
        probeLines.push(`  if (__r === __r) {}`);
      }
    } else {
      const ctorArgs = decl.ctorParams.map((p) => defaultExprForType(p.type, tpToSentinel, classDeclMap, ifaceDeclMap));
      probeLines.push(`  const __inst = new ${decl.name}<${typeArgList}>(${ctorArgs.join(', ')});`);
      for (const meth of decl.methods) {
        const mArgs = meth.params.map((p) => defaultExprForType(p.type, tpToSentinel, classDeclMap, ifaceDeclMap));
        probeLines.push(`  __inst.${meth.name}(${mArgs.join(', ')});`);
      }
    }
    probeLines.push('}');

    const probeContent = probeLines.join('\n') + '\n';
    const hirResp = compileSourcesToTsfgHirV1(
      [...baseFiles, { path: '/src/__tpkg_probe.ts', content: probeContent }],
      { rootFile: '/src/__tpkg_probe.ts', frontendExe: opts.frontendExe },
    );
    if (hirResp.status !== 'ok' || !hirResp.program) {
      const msg = (hirResp.diagnostics ?? []).map((d) => `${d.code}:${d.message}`).join('; ');
      throw new TypeError(`r12-tpkg-generic-hir-failed: failed to compile generic template '${decl.name}': ${msg}`);
    }

    const prog = hirResp.program;
    const modPath = `/src/${decl.moduleRel.replace(/\\/g, '/')}`;

    if (decl.kind === 'function') {
      const specFn = prog.functions.find(
        (f) => f.modulePath === modPath && (f.name === decl.name || f.name.startsWith(`${decl.name}__`)),
      );
      if (!specFn) {
        throw new TypeError(`r12-tpkg-generic-hir-missing: could not locate monomorphized HIR for '${decl.name}'`);
      }

      // Map any monomorphized nested generic class types (e.g. `type:/src/lib.ts:Box__type__src___tpkg_probe_ts___TsfgTP_0_...`)
      // discovered on declared parameters/return back to their parameterized generic form `Box<$TP:T>`!
      const nestedSpecTypeMap = new Map();
      const registerNestedTypeMapping = (declTyStr, loweredTyStr) => {
        if (!declTyStr || !loweredTyStr || !typeStrMentionsAny(declTyStr, allTpNames)) return;
        const app = parseGenericTypeApp(declTyStr);
        if (app && app.typeArgs.length > 0 && loweredTyStr.startsWith('type:')) {
          const parameterized = parameterizeDeclType(declTyStr, allTpNames);
          nestedSpecTypeMap.set(loweredTyStr, parameterized);
          const shortIdx = loweredTyStr.lastIndexOf(':');
          if (shortIdx >= 0) nestedSpecTypeMap.set(loweredTyStr.slice(shortIdx + 1), parameterized);
        }
      };
      for (let pi = 0; pi < decl.params.length && pi < (specFn.params?.length ?? 0); pi++) {
        registerNestedTypeMapping(decl.params[pi].type, specFn.params[pi].type);
      }
      registerNestedTypeMapping(decl.returnType, specFn.returnType);

      const abstractFn = deepReplaceStrings(specFn, (s) => {
        if (nestedSpecTypeMap.has(s)) return nestedSpecTypeMap.get(s);
        if (sentinelTypeIdToParam.has(s)) return sentinelTypeIdToParam.get(s);
        let res = s;
        for (const [k, v] of nestedSpecTypeMap.entries()) {
          if (k.startsWith('type:') && res.includes(k)) res = res.replaceAll(k, v);
        }
        for (const [k, v] of sentinelTypeIdToParam.entries()) {
          if (k.startsWith('type:') && res.includes(k)) res = res.replaceAll(k, v);
        }
        return res;
      });

      // Restore `$TP:<Name>` ONLY on declared param/return slots for scalar-constrained type params
      // so concrete scalars inside the function body (e.g. `const k: i32 = 10`) are NEVER corrupted!
      if (scalarConstrainedParams.size > 0) {
        for (let pi = 0; pi < decl.params.length && pi < (abstractFn.params?.length ?? 0); pi++) {
          if (typeStrMentionsAny(decl.params[pi].type, scalarConstrainedParams)) {
            abstractFn.params[pi].type = parameterizeDeclType(decl.params[pi].type, allTpNames);
          }
        }
        if (typeStrMentionsAny(decl.returnType, scalarConstrainedParams)) {
          abstractFn.returnType = parameterizeDeclType(decl.returnType, allTpNames);
        }
      }

      abstractFn.name = decl.name;
      abstractFn.id = `generic_fn:${decl.name}`;
      abstractFn.exported = true;

      const tpSig = decl.typeParams.map((tp) => (tp.constraint ? `${tp.name} extends ${tp.constraint}` : tp.name)).join(', ');
      const paramSig = decl.params.map((p) => `${p.name}: ${p.type}`).join(', ');
      const dtsSignature = `export declare function ${decl.name}<${tpSig}>(${paramSig}): ${decl.returnType};`;
      const bodyObj = {
        kind: 'function',
        name: decl.name,
        typeParams: decl.typeParams,
        params: decl.params,
        returnType: decl.returnType,
        hirTemplate: abstractFn,
        dtsSignature,
      };
      templates.push({
        ...bodyObj,
        templateDigest: sha256(Buffer.from(canonical(bodyObj), 'utf8')),
      });
    } else {
      const specType = prog.types.find(
        (t) => t.modulePath === modPath && (t.name === decl.name || t.name.startsWith(`${decl.name}__`)),
      );
      if (!specType) {
        throw new TypeError(`r12-tpkg-generic-hir-missing: could not locate monomorphized class HIR for '${decl.name}'`);
      }
      const selfTypeId = specType.id;
      const specCtor = prog.functions.find((f) => f.id === specType.constructorId) ?? null;
      const specMethods = (specType.methods ?? [])
        .map((ms) => prog.functions.find((f) => f.id === ms.functionId))
        .filter(Boolean);

      const abstractStr = (s) => {
        if (s === selfTypeId || s === specType.name) return `$SELF:${decl.name}`;
        if (sentinelTypeIdToParam.has(s)) return sentinelTypeIdToParam.get(s);
        let res = s;
        if (res.includes(selfTypeId)) res = res.replaceAll(selfTypeId, `$SELF:${decl.name}`);
        for (const [k, v] of sentinelTypeIdToParam.entries()) {
          if (k.startsWith('type:') && res.includes(k)) res = res.replaceAll(k, v);
        }
        return res;
      };

      const abstractType = deepReplaceStrings(specType, abstractStr);
      abstractType.name = decl.name;
      abstractType.id = `generic_type:${decl.name}`;
      const abstractCtor = specCtor ? deepReplaceStrings(specCtor, abstractStr) : null;
      if (abstractCtor) abstractCtor.name = `${decl.name}.constructor`;
      const abstractMethods = specMethods.map((mf) => {
        const am = deepReplaceStrings(mf, abstractStr);
        const hashIdx = am.name.indexOf('#');
        if (hashIdx >= 0) am.name = `${decl.name}${am.name.slice(hashIdx)}`;
        return am;
      });

      // Restore `$TP:<Name>` on declared field/ctor/method signatures for scalar-constrained class type params
      if (scalarConstrainedParams.size > 0) {
        const fieldDeclByName = new Map((decl.fields ?? []).map((f) => [f.name, f.type]));
        for (const f of abstractType.fields ?? []) {
          const dt = fieldDeclByName.get(f.name);
          if (dt && typeStrMentionsAny(dt, scalarConstrainedParams)) {
            f.type = parameterizeDeclType(dt, allTpNames);
          }
        }
        if (abstractCtor) {
          const nonThis = (abstractCtor.params ?? []).filter((p) => p.name !== 'this');
          for (let pi = 0; pi < decl.ctorParams.length && pi < nonThis.length; pi++) {
            if (typeStrMentionsAny(decl.ctorParams[pi].type, scalarConstrainedParams)) {
              nonThis[pi].type = parameterizeDeclType(decl.ctorParams[pi].type, allTpNames);
            }
          }
        }
        const methDeclByName = new Map(decl.methods.map((mt) => [mt.name, mt]));
        for (const am of abstractMethods) {
          const shortName = am.name.includes('#') ? am.name.slice(am.name.indexOf('#') + 1) : am.name;
          const md = methDeclByName.get(shortName);
          if (!md) continue;
          const nonThis = (am.params ?? []).filter((p) => p.name !== 'this');
          for (let pi = 0; pi < md.params.length && pi < nonThis.length; pi++) {
            if (typeStrMentionsAny(md.params[pi].type, scalarConstrainedParams)) {
              nonThis[pi].type = parameterizeDeclType(md.params[pi].type, allTpNames);
            }
          }
          if (typeStrMentionsAny(md.returnType, scalarConstrainedParams)) {
            am.returnType = parameterizeDeclType(md.returnType, allTpNames);
          }
        }
      }

      const tpSig = decl.typeParams.map((tp) => (tp.constraint ? `${tp.name} extends ${tp.constraint}` : tp.name)).join(', ');
      const fieldLines = (abstractType.fields ?? []).map((f) => `  ${f.name}: ${hirTypeToTs(f.type)};`);
      const ctorSig = `  constructor(${decl.ctorParams.map((p) => `${p.name}: ${p.type}`).join(', ')});`;
      const methLines = decl.methods.map(
        (mt) => `  ${mt.name}(${mt.params.map((p) => `${p.name}: ${p.type}`).join(', ')}): ${mt.returnType};`,
      );
      const heritageStr = decl.heritage ? ` ${decl.heritage}` : '';
      const dtsSignature = [`export declare class ${decl.name}<${tpSig}>${heritageStr} {`, ...fieldLines, ctorSig, ...methLines, '}'].join('\n');

      const bodyObj = {
        kind: 'class',
        name: decl.name,
        typeParams: decl.typeParams,
        heritage: decl.heritage ?? '',
        ctorParams: decl.ctorParams,
        methods: decl.methods,
        hirTemplate: {
          typeDecl: abstractType,
          constructorFn: abstractCtor,
          methodFns: abstractMethods,
        },
        dtsSignature,
      };
      templates.push({
        ...bodyObj,
        templateDigest: sha256(Buffer.from(canonical(bodyObj), 'utf8')),
      });
    }
  }

  templates.sort((a, b) => a.name.localeCompare(b.name));
  return templates;
}

export function mangleGenericName(baseName, typeArgs) {
  return `${baseName}__${typeArgs.map((a) => String(a).trim().replace(/[^A-Za-z0-9_]/g, '_')).join('__')}`;
}

/**
 * Monomorphize / instantiate a `tsfg.hir.v1` Generic HIR Template directly from a loaded `.tpkg`
 * with concrete `typeArgs` (completely detached from original `.ts` source files!).
 */
export function instantiateGenericTemplate(loadedPkg, templateName, typeArgs) {
  const templates = loadedPkg?.genericTemplates ?? [];
  const tmpl = templates.find((t) => t.name === templateName);
  if (!tmpl) {
    throw new TypeError(`r12-tpkg-generic-missing: generic template '${templateName}' not found in package '${loadedPkg?.name ?? 'unknown'}'`);
  }
  if (!Array.isArray(typeArgs) || typeArgs.length !== tmpl.typeParams.length) {
    throw new TypeError(
      `r12-tpkg-generic-arity: '${templateName}' expects ${tmpl.typeParams.length} type arguments, got ${typeArgs?.length ?? 0}`,
    );
  }
  for (let i = 0; i < typeArgs.length; i++) {
    const ta = typeArgs[i];
    if (typeof ta !== 'string' || !ta.trim() || FORBIDDEN_GENERIC_TYPE_ARGS.has(ta.trim())) {
      throw new TypeError(`r01-forbid-any: invalid generic type argument '${ta}'`);
    }
    const constraint = tmpl.typeParams[i].constraint;
    if (constraint && PRIMITIVE_SCALAR_TYPES.has(constraint)) {
      const trimmed = ta.trim();
      const ok = trimmed === constraint || (constraint === 'number' && (INT_SCALAR_TYPES.has(trimmed) || FLOAT_SCALAR_TYPES.has(trimmed)));
      if (!ok) {
        throw new TypeError(
          `r12-tpkg-generic-constraint: type argument '${trimmed}' does not satisfy constraint '${tmpl.typeParams[i].name} extends ${constraint}'`,
        );
      }
    }
  }

  const substMap = new Map();
  for (let i = 0; i < tmpl.typeParams.length; i++) {
    substMap.set(`$TP:${tmpl.typeParams[i].name}`, typeArgs[i].trim());
  }
  const mangledName = mangleGenericName(tmpl.name, typeArgs);
  substMap.set(`$SELF:${tmpl.name}`, mangledName);

  const replaceToken = (s) => {
    if (substMap.has(s)) return substMap.get(s);
    let out = s;
    for (const [k, v] of substMap.entries()) {
      if (out.includes(k)) out = out.replaceAll(k, v);
    }
    return out;
  };

  if (tmpl.kind === 'function') {
    const concreteFn = deepReplaceStrings(tmpl.hirTemplate, replaceToken);
    concreteFn.name = mangledName;
    concreteFn.id = `fn:/__tpkg__/${loadedPkg.name}:${mangledName}`;
    const paramTypes = (concreteFn.params ?? []).map((p) => p.type);
    concreteFn.signatureKey = `${mangledName}(${paramTypes.join(',')})->${concreteFn.returnType}`;
    concreteFn.signatureHash = sha256(Buffer.from(concreteFn.signatureKey, 'utf8'));
    return {
      kind: 'function',
      name: tmpl.name,
      mangledName,
      typeArgs: [...typeArgs],
      templateDigest: tmpl.templateDigest,
      hirFunction: concreteFn,
    };
  }

  const concreteType = deepReplaceStrings(tmpl.hirTemplate.typeDecl, replaceToken);
  concreteType.name = mangledName;
  concreteType.id = `type:/__tpkg__/${loadedPkg.name}:${mangledName}`;
  const concreteCtor = tmpl.hirTemplate.constructorFn ? deepReplaceStrings(tmpl.hirTemplate.constructorFn, replaceToken) : null;
  if (concreteCtor) {
    concreteCtor.id = `ctor:/__tpkg__/${loadedPkg.name}:${mangledName}`;
    concreteCtor.name = `${mangledName}.constructor`;
    concreteCtor.ownerClass = concreteType.id;
    concreteType.constructorId = concreteCtor.id;
  }
  const concreteMethods = (tmpl.hirTemplate.methodFns ?? []).map((mf) => {
    const cm = deepReplaceStrings(mf, replaceToken);
    const shortName = cm.name.includes('#') ? cm.name.slice(cm.name.indexOf('#') + 1) : cm.name;
    cm.id = `method:/__tpkg__/${loadedPkg.name}:${mangledName}#${shortName}`;
    cm.name = `${mangledName}#${shortName}`;
    cm.ownerClass = concreteType.id;
    return cm;
  });
  return {
    kind: 'class',
    name: tmpl.name,
    mangledName,
    typeArgs: [...typeArgs],
    templateDigest: tmpl.templateDigest,
    hirType: concreteType,
    hirConstructor: concreteCtor,
    hirMethods: concreteMethods,
  };
}

// ============================================================================
// Complete, Fail-Closed `tsfg.hir.v1` -> TypeScript Materializer
// Covers EVERY `tsfgHirStmt.Kind` (16/16) and EVERY `tsfgHirExpr.Kind` (49/49)!
// ============================================================================
function hirTypeToTs(ty, mangleGenericMap = null) {
  if (!ty) return 'void';
  let s = String(ty).trim();
  if (s.startsWith('$TP:')) return s.slice(4);
  if (s.startsWith('$SELF:')) return s.slice(6);

  // Union types `A|B`
  const unionParts = splitTopLevelBy(s, '|');
  if (unionParts.length > 1) {
    return unionParts.map((p) => hirTypeToTs(p, mangleGenericMap)).join(' | ');
  }

  // Readonly prefix `ro:...`
  if (s.startsWith('ro:')) {
    const inner = s.slice(3);
    if (inner.startsWith('Array<') && inner.endsWith('>')) {
      return `ReadonlyArray<${hirTypeToTs(inner.slice(6, -1), mangleGenericMap)}>`;
    }
    if (inner.startsWith('[') && inner.endsWith(']')) {
      return `readonly ${hirTypeToTs(inner, mangleGenericMap)}`;
    }
    return hirTypeToTs(inner, mangleGenericMap);
  }

  // Tuple types `[A,B]`
  if (s.startsWith('[') && s.endsWith(']')) {
    const elems = splitTopLevelCommas(s.slice(1, -1));
    return `[${elems.map((e) => hirTypeToTs(e, mangleGenericMap)).join(', ')}]`;
  }

  // Function signature `fn(a,b)->R`
  if (s.startsWith('fn(')) {
    const pBal = readBalanced(s, 2, '(', ')');
    if (pBal && s.slice(pBal.end).startsWith('->')) {
      const pTypes = splitTopLevelCommas(pBal.inner);
      const retT = hirTypeToTs(s.slice(pBal.end + 2), mangleGenericMap);
      const pList = pTypes.map((pt, idx) => `_p${idx}: ${hirTypeToTs(pt, mangleGenericMap)}`).join(', ');
      return `((${pList}) => ${retT})`;
    }
  }

  // Nominal IDs `type:...`, `ctor:...`, `fn:...`, `method:...`, `builtin:...`
  if (/^(?:type|ctor|fn|method|builtin):/.test(s)) {
    const lastColon = s.lastIndexOf(':');
    s = lastColon >= 0 ? s.slice(lastColon + 1) : s;
  }

  // Generic container or user generic class application `Name<A, B>`
  const app = parseGenericTypeApp(s);
  if (app && app.typeArgs.length > 0) {
    const convertedArgs = app.typeArgs.map((a) => hirTypeToTs(a, mangleGenericMap));
    if (mangleGenericMap && mangleGenericMap.has(app.base)) {
      return mangleGenericName(app.base, convertedArgs);
    }
    return `${app.base}<${convertedArgs.join(', ')}>`;
  }

  return s;
}

const CHECKED_CONV_FN = Object.freeze({
  i8: 'toI8', u8: 'toU8', i16: 'toI16', u16: 'toU16',
  i32: 'toI32', u32: 'toU32', i64: 'toI64', u64: 'toU64',
  isize: 'toIsize', usize: 'toUsize', f16: 'toF16', f32: 'toF32', f64: 'toF64',
});

const WRAP_CONV_FN = Object.freeze({
  i8: 'wrapI8', u8: 'wrapU8', i16: 'wrapI16', u16: 'wrapU16',
  i32: 'wrapI32', u32: 'wrapU32', i64: 'wrapI64', u64: 'wrapU64',
  isize: 'wrapIsize', usize: 'wrapUsize',
});

const REINTERPRET_CONV_FN = Object.freeze({
  u16: 'f16ToU16Bits', f16: 'u16BitsToF16',
  u32: 'f32ToU32Bits', f32: 'u32BitsToF32',
  u64: 'f64ToU64Bits', f64: 'u64BitsToF64',
});

function normalizeEmitCtx(ctxOrMap) {
  if (ctxOrMap instanceof Map) {
    return { fnNameById: ctxOrMap, fnById: new Map(), typeNameById: new Map(), mangleGenericMap: null, forV3: false, loopSeq: { n: 0 } };
  }
  return {
    fnNameById: ctxOrMap?.fnNameById ?? new Map(),
    fnById: ctxOrMap?.fnById ?? new Map(),
    typeNameById: ctxOrMap?.typeNameById ?? new Map(),
    mangleGenericMap: ctxOrMap?.mangleGenericMap ?? null,
    forV3: Boolean(ctxOrMap?.forV3),
    loopSeq: ctxOrMap?.loopSeq ?? { n: 0 },
  };
}

export function emitHirExpr(expr, ctxOrMap = new Map()) {
  if (!expr) return 'undefined';
  const ctx = normalizeEmitCtx(ctxOrMap);
  const emit = (e) => emitHirExpr(e, ctx);
  const tyStr = (t) => hirTypeToTs(t, ctx.mangleGenericMap);

  switch (expr.kind) {
    case 'int_lit':
      return String(expr.intVal ?? '0');
    case 'float_lit':
      return String(expr.floatVal ?? '0');
    case 'bool_lit':
      return expr.boolVal ? 'true' : 'false';
    case 'str_lit':
      return JSON.stringify(expr.strVal ?? '');
    case 'undef':
      return 'undefined';
    case 'null':
      return 'null';
    case 'this':
      return 'this';
    case 'local':
    case 'env_var':
    case 'global':
      return expr.name;
    case 'fn_ref':
      return ctx.fnNameById.get(expr.target) ?? expr.name;
    case 'unary': {
      const operand = emit(expr.left ?? expr.receiver);
      if (expr.prefix === false) return `(${operand}${expr.op})`;
      return `(${expr.op}${operand})`;
    }
    case 'binary':
      return `(${emit(expr.left)} ${expr.op} ${emit(expr.right)})`;
    case 'assign':
      return `(${emit(expr.left)} ${expr.op || '='} ${emit(expr.right)})`;
    case 'ternary':
      return `(${emit(expr.cond)} ? ${emit(expr.then)} : ${emit(expr.else)})`;
    case 'prop_get':
      return `${emit(expr.receiver)}.${expr.name}`;
    case 'opt_prop':
      return `${emit(expr.receiver)}?.${expr.name}`;
    case 'prop_set':
      return `(${emit(expr.receiver)}.${expr.name} ${expr.op || '='} ${emit(expr.right ?? expr.left)})`;
    case 'elem_get': {
      const idx = expr.args?.[0] ?? expr.left;
      return `${emit(expr.receiver)}[${emit(idx)}]`;
    }
    case 'opt_elem': {
      const idx = expr.args?.[0] ?? expr.left;
      return `${emit(expr.receiver)}?.[${emit(idx)}]`;
    }
    case 'elem_set': {
      const idx = expr.args?.[0] ?? expr.left;
      const val = expr.args?.[1] ?? expr.right;
      return `(${emit(expr.receiver)}[${emit(idx)}] ${expr.op || '='} ${emit(val)})`;
    }
    case 'call': {
      const callee = ctx.fnNameById.get(expr.target) ?? expr.name;
      const args = (expr.args ?? []).map(emit).join(', ');
      return `${callee}(${args})`;
    }
    case 'call_indirect': {
      const callee = emit(expr.receiver ?? expr.left);
      const args = (expr.args ?? []).map(emit).join(', ');
      return `(${callee})(${args})`;
    }
    case 'opt_call': {
      const callee = emit(expr.receiver ?? expr.left);
      const args = (expr.args ?? []).map(emit).join(', ');
      return `(${callee})?.(${args})`;
    }
    case 'method_call': {
      const recv = emit(expr.receiver);
      const args = (expr.args ?? []).map(emit).join(', ');
      const dot = expr.optional ? '?.' : '.';
      return `${recv}${dot}${expr.name}(${args})`;
    }
    case 'super_ctor': {
      const args = (expr.args ?? []).map(emit).join(', ');
      return `super(${args})`;
    }
    case 'super_method': {
      const targetFn = ctx.fnById.get(expr.target);
      if (targetFn?.kind === 'getter') return `super.${expr.name}`;
      if (targetFn?.kind === 'setter') return `(super.${expr.name} = ${emit(expr.args?.[0])})`;
      const args = (expr.args ?? []).map(emit).join(', ');
      return `super.${expr.name}(${args})`;
    }
    case 'new': {
      const cls = ctx.typeNameById.get(expr.target) ?? tyStr(expr.target || expr.type);
      const args = (expr.args ?? []).map(emit).join(', ');
      return `new ${cls}(${args})`;
    }
    case 'array_lit':
      return `[${(expr.args ?? []).map(emit).join(', ')}]`;
    case 'tuple_lit':
      return `[${(expr.args ?? []).map(emit).join(', ')}]`;
    case 'object_lit': {
      const parts = (expr.props ?? []).map((p) => {
        if (p.spread) return `...${emit(p.value)}`;
        const keyStr = /^[A-Za-z_$]\w*$/.test(p.key) ? p.key : JSON.stringify(p.key);
        return `${keyStr}: ${emit(p.value)}`;
      });
      return `({ ${parts.join(', ')} })`;
    }
    case 'closure': {
      const clFn = ctx.fnById.get(expr.target);
      if (!clFn) {
        throw new TypeError(`r12-hir-missing-closure: closure function '${expr.target}' not found in HIR program`);
      }
      const ps = (clFn.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
      const ret = tyStr(clFn.returnType);
      const bodyLines = emitHirStmts(clFn.body, ctx, '    ');
      return `((${ps}): ${ret} => {\n${bodyLines.join('\n')}\n  })`;
    }
    case 'typeof':
      return `(typeof ${emit(expr.left)})`;
    case 'instanceof': {
      const rhs = ctx.typeNameById.get(expr.target) ?? tyStr(expr.target);
      return `(${emit(expr.left)} instanceof ${rhs})`;
    }
    case 'cast':
      return `(${emit(expr.left ?? expr.args?.[0])} as ${tyStr(expr.type)})`;
    case 'convert': {
      const arg = emit(expr.left ?? expr.args?.[0]);
      const target = tyStr(expr.type);
      if (ctx.forV3) return `(${arg} as ${target})`;
      if (expr.convKind === 'wrap' && WRAP_CONV_FN[target]) return `${WRAP_CONV_FN[target]}(${arg})`;
      if (expr.convKind === 'reinterpret' && REINTERPRET_CONV_FN[target]) return `${REINTERPRET_CONV_FN[target]}(${arg})`;
      if (CHECKED_CONV_FN[target]) return `${CHECKED_CONV_FN[target]}(${arg})`;
      return `(${arg} as ${target})`;
    }
    case 'non_null':
      return `(${emit(expr.left)}!)`;
    case 'nullish':
      return `(${emit(expr.left)} ?? ${emit(expr.right)})`;
    case 'read_span': {
      const args = (expr.args ?? []).map(emit).join(', ');
      return `readSpan(${emit(expr.receiver)}, ${args})`;
    }
    case 'mut_span': {
      const args = (expr.args ?? []).map(emit).join(', ');
      return `mutSpan(${emit(expr.receiver)}, ${args})`;
    }
    case 'string_view': {
      const dot = expr.optional ? '?.' : '.';
      if (expr.op === 'from_string_strict') return `stringView(${emit(expr.left)})`;
      if (expr.op === 'from_string_lossy') return `stringViewLossy(${emit(expr.left)})`;
      if (expr.op === 'to_string') return `stringFromUtf8(${emit(expr.left)})`;
      if (expr.op === 'byte_length') return `${emit(expr.receiver)}${dot}byteLength`;
      if (expr.op === 'byte_at') return `${emit(expr.receiver)}${dot}byteAt(${(expr.args ?? []).map(emit).join(', ')})`;
      throw new TypeError(`r12-hir-unsupported-expr: unrecognized string_view op '${expr.op}'`);
    }
    case 'math_op': {
      const args = (expr.args ?? []).map(emit).join(', ');
      if (expr.op === 'isNaN' || expr.op === 'isFinite') return `${expr.op}(${args})`;
      if (String(expr.op ?? '').startsWith('Number.')) return `${expr.op}(${args})`;
      return `Math.${expr.op}(${args})`;
    }
    case 'str_op': {
      const dot = expr.optional ? '?.' : '.';
      if (expr.op === 'concat') return `(${emit(expr.left)} + ${emit(expr.right)})`;
      if (expr.op === 'length') return `${emit(expr.receiver)}${dot}length`;
      if (expr.op === 'index') return `${emit(expr.receiver)}[${emit(expr.args?.[0] ?? expr.left)}]`;
      if (expr.op === 'to_string') {
        const target = emit(expr.left ?? expr.receiver);
        return `(${target})${dot}toString(${(expr.args ?? []).map(emit).join(', ')})`;
      }
      return `${emit(expr.receiver)}${dot}${expr.op}(${(expr.args ?? []).map(emit).join(', ')})`;
    }
    case 'arr_op': {
      const dot = expr.optional ? '?.' : '.';
      if (expr.op === 'length') return `${emit(expr.receiver)}${dot}length`;
      return `${emit(expr.receiver)}${dot}${expr.op}(${(expr.args ?? []).map(emit).join(', ')})`;
    }
    case 'map_op': {
      const dot = expr.optional ? '?.' : '.';
      if (expr.op === 'new') return `new ${tyStr(expr.type)}()`;
      if (expr.op === 'size') return `${emit(expr.receiver)}${dot}size`;
      return `${emit(expr.receiver)}${dot}${expr.op}(${(expr.args ?? []).map(emit).join(', ')})`;
    }
    case 'set_op': {
      const dot = expr.optional ? '?.' : '.';
      if (expr.op === 'new') return `new ${tyStr(expr.type)}()`;
      if (expr.op === 'size') return `${emit(expr.receiver)}${dot}size`;
      return `${emit(expr.receiver)}${dot}${expr.op}(${(expr.args ?? []).map(emit).join(', ')})`;
    }
    case 'gpu_builtin':
      return `${expr.op}()`;
    case 'seq':
      return `(${(expr.args ?? []).map(emit).join(', ')})`;
    case 'spread':
      return `...${emit(expr.left)}`;
    default:
      throw new TypeError(`r12-hir-unsupported-expr: unrecognized tsfgHirExpr kind '${expr.kind}'`);
  }
}

export function emitHirStmts(stmts, ctxOrMap = new Map(), indent = '  ') {
  const ctx = normalizeEmitCtx(ctxOrMap);
  const emit = (e) => emitHirExpr(e, ctx);
  const tyStr = (t) => hirTypeToTs(t, ctx.mangleGenericMap);
  const lines = [];

  for (const st of stmts ?? []) {
    const labelPfx = st.label && st.kind !== 'break' && st.kind !== 'continue' && st.kind !== 'labeled'
      ? `${st.label}: `
      : '';
    switch (st.kind) {
      case 'var': {
        const kw = st.mutable ? 'let' : 'const';
        const ty = st.type ? `: ${tyStr(st.type)}` : '';
        const init = st.expr ? ` = ${emit(st.expr)}` : '';
        lines.push(`${indent}${kw} ${st.name}${ty}${init};`);
        break;
      }
      case 'return':
        lines.push(st.expr ? `${indent}return ${emit(st.expr)};` : `${indent}return;`);
        break;
      case 'expr':
        lines.push(`${indent}${emit(st.expr)};`);
        break;
      case 'if': {
        lines.push(`${indent}if (${emit(st.cond)}) {`);
        lines.push(...emitHirStmts(st.then, ctx, indent + '  '));
        if (st.else && st.else.length > 0) {
          lines.push(`${indent}} else {`);
          lines.push(...emitHirStmts(st.else, ctx, indent + '  '));
        }
        lines.push(`${indent}}`);
        break;
      }
      case 'while': {
        lines.push(`${indent}${labelPfx}while (${emit(st.cond)}) {`);
        lines.push(...emitHirStmts(st.body, ctx, indent + '  '));
        lines.push(`${indent}}`);
        break;
      }
      case 'do_while': {
        if (ctx.forV3) {
          const fl = `__do_${ctx.loopSeq.n++}`;
          lines.push(`${indent}{`);
          lines.push(`${indent}  let ${fl}: bool = true;`);
          lines.push(`${indent}  while (${fl} || (${emit(st.cond)})) {`);
          lines.push(`${indent}    ${fl} = false;`);
          lines.push(...emitHirStmts(st.body, ctx, indent + '    '));
          lines.push(`${indent}  }`);
          lines.push(`${indent}}`);
        } else {
          lines.push(`${indent}${labelPfx}do {`);
          lines.push(...emitHirStmts(st.body, ctx, indent + '  '));
          lines.push(`${indent}} while (${emit(st.cond)});`);
        }
        break;
      }
      case 'for': {
        if (ctx.forV3) {
          const condStr = st.cond ? emit(st.cond) : 'true';
          lines.push(`${indent}{`);
          if (st.init) {
            if (st.init.kind === 'block') {
              lines.push(...emitHirStmts(st.init.body, ctx, indent + '  '));
            } else {
              lines.push(...emitHirStmts([st.init], ctx, indent + '  '));
            }
          }
          lines.push(`${indent}  while (${condStr}) {`);
          lines.push(...emitHirStmts(st.body, ctx, indent + '    '));
          if (st.update) lines.push(`${indent}    ${emit(st.update)};`);
          lines.push(`${indent}  }`);
          lines.push(`${indent}}`);
        } else {
          const condStr = st.cond ? emit(st.cond) : '';
          const updStr = st.update ? emit(st.update) : '';
          if (st.init && st.init.kind === 'block') {
            lines.push(`${indent}{`);
            lines.push(...emitHirStmts(st.init.body, ctx, indent + '  '));
            lines.push(`${indent}  ${labelPfx}for (; ${condStr}; ${updStr}) {`);
            lines.push(...emitHirStmts(st.body, ctx, indent + '    '));
            lines.push(`${indent}  }`);
            lines.push(`${indent}}`);
          } else {
            let initStr = '';
            if (st.init?.kind === 'var') {
              const kw = st.init.mutable ? 'let' : 'const';
              const ty = st.init.type ? `: ${tyStr(st.init.type)}` : '';
              const initVal = st.init.expr ? ` = ${emit(st.init.expr)}` : '';
              initStr = `${kw} ${st.init.name}${ty}${initVal}`;
            } else if (st.init?.kind === 'expr') {
              initStr = emit(st.init.expr);
            } else if (st.init) {
              throw new TypeError(`r12-hir-unsupported-stmt: unsupported for-init kind '${st.init.kind}'`);
            }
            lines.push(`${indent}${labelPfx}for (${initStr}; ${condStr}; ${updStr}) {`);
            lines.push(...emitHirStmts(st.body, ctx, indent + '  '));
            lines.push(`${indent}}`);
          }
        }
        break;
      }
      case 'for_of': {
        if (ctx.forV3) {
          const arrVar = `__fo_arr_${ctx.loopSeq.n++}`;
          const idxVar = `__fo_idx_${ctx.loopSeq.n++}`;
          const elTy = st.type && st.type !== 'unknown' ? `: ${tyStr(st.type)}` : '';
          lines.push(`${indent}{`);
          lines.push(`${indent}  const ${arrVar} = ${emit(st.expr)};`);
          lines.push(`${indent}  let ${idxVar}: i32 = 0;`);
          lines.push(`${indent}  while (${idxVar} < (${arrVar}.length as i32)) {`);
          lines.push(`${indent}    const ${st.name}${elTy} = ${arrVar}[${idxVar}];`);
          lines.push(...emitHirStmts(st.body, ctx, indent + '    '));
          lines.push(`${indent}    ${idxVar} = ${idxVar} + 1;`);
          lines.push(`${indent}  }`);
          lines.push(`${indent}}`);
        } else {
          lines.push(`${indent}${labelPfx}for (const ${st.name} of ${emit(st.expr)}) {`);
          lines.push(...emitHirStmts(st.body, ctx, indent + '  '));
          lines.push(`${indent}}`);
        }
        break;
      }
      case 'ecs_for_query': {
        const vars = (st.iterVars ?? []).map((v) => v || '').join(', ');
        lines.push(`${indent}${labelPfx}for (const [${vars}] of ${emit(st.expr)}) {`);
        lines.push(...emitHirStmts(st.body, ctx, indent + '  '));
        lines.push(`${indent}}`);
        break;
      }
      case 'switch': {
        lines.push(`${indent}${labelPfx}switch (${emit(st.expr)}) {`);
        for (const c of st.cases ?? []) {
          lines.push(c.test ? `${indent}  case ${emit(c.test)}:` : `${indent}  default:`);
          lines.push(...emitHirStmts(c.body, ctx, indent + '    '));
        }
        lines.push(`${indent}}`);
        break;
      }
      case 'try': {
        lines.push(`${indent}try {`);
        lines.push(...emitHirStmts(st.body, ctx, indent + '  '));
        if (st.hasCatch) {
          const catchHead = st.catchVar ? `catch (${st.catchVar})` : 'catch';
          lines.push(`${indent}} ${catchHead} {`);
          lines.push(...emitHirStmts(st.catchBody, ctx, indent + '  '));
        }
        if (st.finally && st.finally.length > 0) {
          lines.push(`${indent}} finally {`);
          lines.push(...emitHirStmts(st.finally, ctx, indent + '  '));
        }
        lines.push(`${indent}}`);
        break;
      }
      case 'throw':
        lines.push(`${indent}throw ${emit(st.expr)};`);
        break;
      case 'block': {
        lines.push(`${indent}{`);
        lines.push(...emitHirStmts(st.body, ctx, indent + '  '));
        lines.push(`${indent}}`);
        break;
      }
      case 'labeled': {
        lines.push(`${indent}${st.label}:`);
        lines.push(...emitHirStmts(st.body, ctx, indent));
        break;
      }
      case 'break':
        lines.push(st.label ? `${indent}break ${st.label};` : `${indent}break;`);
        break;
      case 'continue':
        lines.push(st.label ? `${indent}continue ${st.label};` : `${indent}continue;`);
        break;
      default:
        throw new TypeError(`r12-hir-unsupported-stmt: unrecognized tsfgHirStmt kind '${st.kind}'`);
    }
  }
  return lines;
}

function emitConcreteSpecializationLines(spec, ctx) {
  const lines = [];
  const tyStr = (t) => hirTypeToTs(t, ctx.mangleGenericMap);
  if (spec.kind === 'function') {
    const fn = spec.hirFunction;
    const ps = (fn.params ?? []).map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
    lines.push(`export function ${spec.mangledName}(${ps}): ${tyStr(fn.returnType)} {`);
    lines.push(...emitHirStmts(fn.body, ctx, '  '));
    lines.push('}');
    return lines;
  }
  const td = spec.hirType;
  lines.push(`export class ${spec.mangledName} {`);
  for (const f of td.fields ?? []) {
    lines.push(`  ${f.name}: ${tyStr(f.type)};`);
  }
  if (spec.hirConstructor) {
    const ctor = spec.hirConstructor;
    const ps = (ctor.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
    const bodyStmts = (ctor.body ?? []).filter((st) => !(st.kind === 'return' && st.expr?.kind === 'this'));
    lines.push(`  constructor(${ps}) {`);
    lines.push(...emitHirStmts(bodyStmts, ctx, '    '));
    lines.push('  }');
  }
  for (const mf of spec.hirMethods ?? []) {
    const shortName = mf.name.includes('#') ? mf.name.slice(mf.name.indexOf('#') + 1) : mf.name;
    const ps = (mf.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
    lines.push(`  ${shortName}(${ps}): ${tyStr(mf.returnType)} {`);
    lines.push(...emitHirStmts(mf.body, ctx, '    '));
    lines.push('  }');
  }
  lines.push('}');
  return lines;
}

/**
 * Reconstruct a linkable tsfg module strictly from a `.tpkg`'s archived `tsfg.hir.v1` concrete HIR
 * and `genericTemplates` (ZERO access to deleted original `.ts` source files!).
 */
export function materializeDetachedPackageModule(loadedPkg, opts = {}) {
  const includeGenericTemplates = opts.includeGenericTemplates ?? true;
  const concreteSpecializations = opts.concreteSpecializations ?? [];
  const forV3 = Boolean(opts.forV3);
  const mangleGenericMap = opts.mangleGenericMap ?? null;

  const lines = [
    `// Materialized from precompiled .tpkg '${loadedPkg.name}@${loadedPkg.version}' (digest: ${loadedPkg.digest})`,
  ];
  const fnNameById = new Map();
  const fnById = new Map();
  const typeNameById = new Map();
  const prog = loadedPkg.hirProgram;

  if (prog) {
    for (const fn of prog.functions ?? []) {
      fnNameById.set(fn.id, fn.name);
      fnById.set(fn.id, fn);
    }
    for (const td of prog.types ?? []) {
      typeNameById.set(td.id, td.name);
    }
  }
  const ctx = { fnNameById, fnById, typeNameById, mangleGenericMap, forV3, loopSeq: { n: 0 } };
  const tyStr = (t) => hirTypeToTs(t, mangleGenericMap);

  if (prog) {
    const ctorAndMethodIds = new Set();
    // Emit concrete interfaces (omitted only when lowering for legacy `--program-facts-io-v3`)
    if (!forV3) {
      for (const td of prog.types ?? []) {
        if (td.kind !== 'interface') continue;
        lines.push(`export interface ${td.name} {`);
        for (const f of td.fields ?? []) {
          const ro = f.readonly ? 'readonly ' : '';
          const opt = f.optional ? '?' : '';
          lines.push(`  ${ro}${f.name}${opt}: ${tyStr(f.type)};`);
        }
        for (const ms of td.methods ?? []) {
          const ps = (ms.paramTypes ?? []).map((pt, idx) => `_p${idx}: ${tyStr(pt)}`).join(', ');
          const opt = ms.optional ? '?' : '';
          lines.push(`  ${ms.name}${opt}(${ps}): ${tyStr(ms.returnType)};`);
        }
        lines.push('}');
      }
    }
    // Emit concrete classes / @value / @component types from archived HIR
    for (const td of prog.types ?? []) {
      if (td.kind === 'interface' || td.kind === 'struct_lit' || td.kind === 'tuple') continue;
      if (td.kind === 'component') lines.push('@component');
      else if (td.kind === 'value') lines.push('@value');
      const ext = td.baseClass ? ` extends ${typeNameById.get(td.baseClass) ?? tyStr(td.baseClass)}` : '';
      const impls = (td.implements ?? []).length > 0
        ? ` implements ${td.implements.map((id) => typeNameById.get(id) ?? tyStr(id)).join(', ')}`
        : '';
      lines.push(`export class ${td.name}${ext}${impls} {`);
      for (const f of td.fields ?? []) {
        const ro = f.readonly ? 'readonly ' : '';
        const defExpr = f.defaultVal ? ` = ${emitHirExpr(f.defaultVal, ctx)}` : '';
        lines.push(`  ${ro}${f.name}: ${tyStr(f.type)}${defExpr};`);
      }
      if (td.constructorId) {
        ctorAndMethodIds.add(td.constructorId);
        const ctor = fnById.get(td.constructorId);
        if (ctor) {
          const ps = (ctor.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
          const bodyStmts = (ctor.body ?? []).filter((st) => !(st.kind === 'return' && st.expr?.kind === 'this'));
          lines.push(`  constructor(${ps}) {`);
          lines.push(...emitHirStmts(bodyStmts, ctx, '    '));
          lines.push('  }');
        }
      }
      for (const ms of td.methods ?? []) {
        ctorAndMethodIds.add(ms.functionId);
        const mfn = fnById.get(ms.functionId);
        if (!mfn) continue;
        const ps = (mfn.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
        const prefix = ms.kind === 'getter' ? 'get ' : ms.kind === 'setter' ? 'set ' : ms.kind === 'static_method' ? 'static ' : '';
        const retSig = ms.kind === 'setter' ? '' : `: ${tyStr(mfn.returnType)}`;
        lines.push(`  ${prefix}${ms.name}(${ps})${retSig} {`);
        lines.push(...emitHirStmts(mfn.body, ctx, '    '));
        lines.push('  }');
      }
      lines.push('}');
    }
    // Emit concrete globals
    for (const g of prog.globals ?? []) {
      const kw = g.mutable ? 'let' : 'const';
      const exp = g.exported ? 'export ' : '';
      const init = g.initExpr ? ` = ${emitHirExpr(g.initExpr, ctx)}` : '';
      lines.push(`${exp}${kw} ${g.name}: ${tyStr(g.type)}${init};`);
    }
    // Emit concrete functions, `@system` kernels, and `@gpu_kernel` kernels
    for (const fn of prog.functions ?? []) {
      if (ctorAndMethodIds.has(fn.id)) continue;
      if (fn.kind !== 'function' && fn.kind !== 'ecs_system' && fn.kind !== 'gpu_kernel') continue;
      // In v3 concrete compilation mode, skip ECS/GPU kernel bodies that use prelude-only types (Query/StorageBuffer)
      if (forV3 && (fn.kind === 'ecs_system' || fn.kind === 'gpu_kernel')) continue;
      if (fn.kind === 'ecs_system') lines.push('@system');
      else if (fn.kind === 'gpu_kernel') lines.push('@gpu_kernel');
      const exp = fn.exported ? 'export ' : '';
      const ps = (fn.params ?? []).map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
      lines.push(`${exp}function ${fn.name}(${ps}): ${tyStr(fn.returnType)} {`);
      lines.push(...emitHirStmts(fn.body, ctx, '  '));
      lines.push('}');
    }
  }

  // Emit requested concrete generic specializations (for `--program-facts-io-v3` linkage without raw `<T>`!)
  for (const spec of concreteSpecializations) {
    lines.push(...emitConcreteSpecializationLines(spec, ctx));
  }

  // Emit generic HIR templates archived in `.tpkg` (for `--tsfg-hir-v1` type checking & detached inspection!)
  if (includeGenericTemplates) {
    for (const tmpl of loadedPkg.genericTemplates ?? []) {
      const tpSig = tmpl.typeParams.map((tp) => (tp.constraint ? `${tp.name} extends ${tp.constraint}` : tp.name)).join(', ');
      if (tmpl.kind === 'function') {
        const fn = tmpl.hirTemplate;
        const ps = (fn.params ?? []).map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
        lines.push(`export function ${tmpl.name}<${tpSig}>(${ps}): ${hirTypeToTs(fn.returnType)} {`);
        lines.push(...emitHirStmts(fn.body, ctx, '  '));
        lines.push('}');
      } else if (tmpl.kind === 'class') {
        const td = tmpl.hirTemplate.typeDecl;
        const heritageStr = tmpl.heritage ? ` ${tmpl.heritage}` : '';
        lines.push(`export class ${tmpl.name}<${tpSig}>${heritageStr} {`);
        for (const f of td.fields ?? []) {
          lines.push(`  ${f.name}: ${hirTypeToTs(f.type)};`);
        }
        if (tmpl.hirTemplate.constructorFn) {
          const ctor = tmpl.hirTemplate.constructorFn;
          const ps = (ctor.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
          const bodyStmts = (ctor.body ?? []).filter((st) => !(st.kind === 'return' && st.expr?.kind === 'this'));
          lines.push(`  constructor(${ps}) {`);
          lines.push(...emitHirStmts(bodyStmts, ctx, '    '));
          lines.push('  }');
        }
        for (const mf of tmpl.hirTemplate.methodFns ?? []) {
          const shortName = mf.name.includes('#') ? mf.name.slice(mf.name.indexOf('#') + 1) : mf.name;
          const ps = (mf.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
          lines.push(`  ${shortName}(${ps}): ${hirTypeToTs(mf.returnType)} {`);
          lines.push(...emitHirStmts(mf.body, ctx, '    '));
          lines.push('  }');
        }
        lines.push('}');
      }
    }
  }

  return lines.join('\n') + '\n';
}

export function materializeMonomorphizedProgram(hirProgram, opts = {}) {
  return materializeDetachedPackageModule(
    {
      name: 'monomorphized',
      version: '1.0.0',
      digest: hirProgram?.staticSchemaHash ?? 'hir',
      hirProgram,
      genericTemplates: [],
    },
    { ...opts, includeGenericTemplates: false },
  );
}

function buildCombinedPackageDts(abiDts, hirProgram, genericTemplates) {
  const sections = [abiDts.trimEnd()];
  const declared = new Set();
  for (const m of abiDts.matchAll(/\bfunction\s+([A-Za-z_]\w*)/g)) declared.add(m[1]);
  for (const m of abiDts.matchAll(/\b(?:interface|class|type)\s+([A-Za-z_]\w*)/g)) declared.add(m[1]);

  if (hirProgram) {
    const fnById = new Map((hirProgram.functions ?? []).map((f) => [f.id, f]));
    const typeNameById = new Map((hirProgram.types ?? []).map((t) => [t.id, t.name]));

    // Export concrete interfaces AND non-component concrete classes (`class`, `value`, `component`)
    for (const td of hirProgram.types ?? []) {
      if (td.kind === 'struct_lit' || td.kind === 'tuple' || declared.has(td.name)) continue;
      declared.add(td.name);
      if (td.kind === 'interface') {
        const iLines = [`export declare interface ${td.name} {`];
        for (const f of td.fields ?? []) {
          const ro = f.readonly ? 'readonly ' : '';
          const opt = f.optional ? '?' : '';
          iLines.push(`  ${ro}${f.name}${opt}: ${hirTypeToTs(f.type)};`);
        }
        for (const ms of td.methods ?? []) {
          const ps = (ms.paramTypes ?? []).map((pt, idx) => `_p${idx}: ${hirTypeToTs(pt)}`).join(', ');
          const opt = ms.optional ? '?' : '';
          iLines.push(`  ${ms.name}${opt}(${ps}): ${hirTypeToTs(ms.returnType)};`);
        }
        iLines.push('}');
        sections.push(iLines.join('\n'));
      } else {
        const ext = td.baseClass ? ` extends ${typeNameById.get(td.baseClass) ?? hirTypeToTs(td.baseClass)}` : '';
        const impls = (td.implements ?? []).length > 0
          ? ` implements ${td.implements.map((id) => typeNameById.get(id) ?? hirTypeToTs(id)).join(', ')}`
          : '';
        const cLines = [`export declare class ${td.name}${ext}${impls} {`];
        for (const f of td.fields ?? []) {
          const ro = f.readonly ? 'readonly ' : '';
          cLines.push(`  ${ro}${f.name}: ${hirTypeToTs(f.type)};`);
        }
        if (td.constructorId && fnById.has(td.constructorId)) {
          const ctor = fnById.get(td.constructorId);
          const ps = (ctor.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
          cLines.push(`  constructor(${ps});`);
        }
        for (const ms of td.methods ?? []) {
          const mfn = fnById.get(ms.functionId);
          const ps = mfn
            ? (mfn.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ')
            : (ms.paramTypes ?? []).map((pt, idx) => `_p${idx}: ${hirTypeToTs(pt)}`).join(', ');
          const ret = hirTypeToTs(mfn?.returnType ?? ms.returnType);
          cLines.push(`  ${ms.name}(${ps}): ${ret};`);
        }
        cLines.push('}');
        sections.push(cLines.join('\n'));
      }
    }

    for (const fn of hirProgram.functions ?? []) {
      if (!fn.exported || declared.has(fn.name)) continue;
      if (fn.kind !== 'function' && fn.kind !== 'ecs_system' && fn.kind !== 'gpu_kernel') continue;
      declared.add(fn.name);
      const ps = (fn.params ?? []).map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
      sections.push(`export declare function ${fn.name}(${ps}): ${hirTypeToTs(fn.returnType)};`);
    }
  }
  for (const tmpl of genericTemplates ?? []) {
    if (declared.has(tmpl.name)) continue;
    declared.add(tmpl.name);
    sections.push(tmpl.dtsSignature);
  }
  return sections.join('\n') + '\n';
}

// ============================================================================
// Untouched-Consumer Specialization & Legacy-v3 Loop Desugaring Helpers
// ============================================================================

/**
 * Scan source text (skipping strings/comments) for concrete instantiations of generic symbols
 * in `genericNameSet` (e.g. `identity<i32>`, `Box<i32>`, `Box<Box<i32>>`), returning both the
 * discovered `(name, typeArgs)` pairs and the minimally rewritten source (`Box<i32>` -> `Box__i32`)
 * while leaving 100% of the rest of the consumer source untouched!
 */
function rewriteGenericInstantiationsInSource(sourceText, genericNameSet) {
  const discovered = []; // Array<{ name, typeArgs, mangledName }>
  const seenKey = new Set();

  const rewritePass = (text) => {
    let out = '';
    let i = 0;
    const n = text.length;
    while (i < n) {
      const sk = skipStringOrComment(text, i);
      if (sk !== i) {
        out += text.slice(i, sk);
        i = sk;
        continue;
      }
      const id = readIdentAt(text, i);
      if (id && genericNameSet.has(id.value)) {
        // Ignore declarations (`function Name<...>` / `class Name<...>`)
        const prevSlice = out.slice(Math.max(0, out.length - 32));
        if (!/\b(?:function|class|interface)\s+$/.test(prevSlice)) {
          const ws = skipWsAndComments(text, id.end);
          if (text[ws] === '<') {
            const bal = readBalanced(text, ws, '<', '>');
            if (bal) {
              // Recursively rewrite nested generic type arguments first (e.g. `Box<Box<i32>>`)
              const rewrittenInner = rewritePass(bal.inner);
              const args = splitTopLevelCommas(rewrittenInner);
              if (args.length > 0) {
                const mangled = mangleGenericName(id.value, args);
                const key = `${id.value}<${args.join(',')}>`;
                if (!seenKey.has(key)) {
                  seenKey.add(key);
                  discovered.push({ name: id.value, typeArgs: args, mangledName: mangled });
                }
                out += mangled;
                i = bal.end;
                continue;
              }
            }
          }
        }
      }
      if (id) {
        out += id.value;
        i = id.end;
      } else {
        out += text[i];
        i += 1;
      }
    }
    return out;
  };

  const text = rewritePass(sourceText);
  return { text, discovered };
}

function stripGenericDeclsFromSource(sourceText, moduleRel) {
  const decls = scanTopLevelDecls(sourceText, moduleRel).filter(
    (d) => (d.kind === 'function' || d.kind === 'class') && d.typeParams.length > 0,
  );
  if (decls.length === 0) return sourceText;
  let out = sourceText;
  for (const d of [...decls].sort((a, b) => b.declStart - a.declStart)) {
    out = out.slice(0, d.declStart) + out.slice(d.declEnd);
  }
  return out;
}

function stripInterfaceDeclsForV3(sourceText, moduleRel) {
  const decls = scanTopLevelDecls(sourceText, moduleRel).filter((d) => d.kind === 'interface');
  if (decls.length === 0) return sourceText;
  let out = sourceText;
  for (const d of [...decls].sort((a, b) => b.declStart - a.declStart)) {
    out = out.slice(0, d.declStart) + out.slice(d.declEnd);
  }
  return out;
}

/**
 * Rewrite ONLY bare `.tpkg` import specifiers and update imported names to include concrete
 * generic specializations (e.g. `import { sumTo, identity, Box } from "math_lib"` ->
 * `import { sumTo, identity__i32, Box__i32 } from "./__tpkg_math_lib"`).
 */
function rewriteDepImportsForConcrete(sourceText, depPlans) {
  let cur = sourceText;
  for (const plan of depPlans) {
    const escaped = plan.pkgName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const re = new RegExp(`import\\s*\\{([^}]*)\\}\\s*from\\s*(['"])${escaped}\\2`, 'g');
    cur = cur.replace(re, (_full, specList, quote) => {
      const items = splitTopLevelCommas(specList);
      const outNames = [];
      const added = new Set();
      for (const item of items) {
        const clean = item.trim();
        if (!clean) continue;
        if (plan.genericNameSet.has(clean)) {
          const mangledList = plan.mangledByTemplate.get(clean) ?? [];
          for (const mn of mangledList) {
            if (!added.has(mn)) {
              added.add(mn);
              outNames.push(mn);
            }
          }
        } else if (!added.has(clean)) {
          added.add(clean);
          outNames.push(clean);
        }
      }
      if (outNames.length === 0) {
        return `import {} from ${quote}${plan.relTarget}${quote}`;
      }
      return `import { ${outNames.join(', ')} } from ${quote}${plan.relTarget}${quote}`;
    });
    // Also catch namespace / default / side-effect bare imports if present
    cur = cur.replace(new RegExp(`(from\\s+['"])${escaped}(['"])`, 'g'), `$1${plan.relTarget}$2`);
  }
  return cur;
}

function splitForHeaderSemicolons(str) {
  const parts = [];
  let paren = 0;
  let bracket = 0;
  let brace = 0;
  let start = 0;
  for (let i = 0; i < str.length; i++) {
    const sk = skipStringOrComment(str, i);
    if (sk !== i) {
      i = sk - 1;
      continue;
    }
    const ch = str[i];
    if (ch === '(') paren += 1;
    else if (ch === ')' && paren > 0) paren -= 1;
    else if (ch === '[') bracket += 1;
    else if (ch === ']' && bracket > 0) bracket -= 1;
    else if (ch === '{') brace += 1;
    else if (ch === '}' && brace > 0) brace -= 1;
    else if (ch === ';' && paren === 0 && bracket === 0 && brace === 0) {
      parts.push(str.slice(start, i));
      start = i + 1;
    }
  }
  parts.push(str.slice(start));
  return parts;
}

/**
 * Targeted in-place `for (init; cond; update) { body }` -> `{ init; while (cond) { body; update; } }`
 * desugaring used ONLY as a legacy fallback when `--program-facts-io-v3` rejects `for` statements
 * in offline environments without `node_modules/typescript`. Leaves all other code 100% untouched!
 */
function desugarForLoopsForV3(sourceText) {
  let out = '';
  let i = 0;
  const n = sourceText.length;
  while (i < n) {
    const sk = skipStringOrComment(sourceText, i);
    if (sk !== i) {
      out += sourceText.slice(i, sk);
      i = sk;
      continue;
    }
    const id = readIdentAt(sourceText, i);
    if (id && id.value === 'for') {
      const pStart = skipWsAndComments(sourceText, id.end);
      if (sourceText[pStart] === '(') {
        const headerBal = readBalanced(sourceText, pStart, '(', ')');
        if (headerBal) {
          const parts = splitForHeaderSemicolons(headerBal.inner);
          if (parts.length === 3) {
            const bStart = skipWsAndComments(sourceText, headerBal.end);
            if (sourceText[bStart] === '{') {
              const bodyBal = readBalanced(sourceText, bStart, '{', '}');
              if (bodyBal) {
                const init = parts[0].trim();
                const cond = parts[1].trim() || 'true';
                const update = parts[2].trim();
                const innerBody = desugarForLoopsForV3(bodyBal.inner);
                const initStmt = init ? `${init}; ` : '';
                const updStmt = update ? ` ${update};` : '';
                out += `{ ${initStmt}while (${cond}) { {${innerBody}}${updStmt} } }`;
                i = bodyBal.end;
                continue;
              }
            }
          }
        }
      }
    }
    if (id) {
      out += id.value;
      i = id.end;
    } else {
      out += sourceText[i];
      i += 1;
    }
  }
  return out;
}

/**
 * Seal a standalone precompiled `.tpkg` archive containing `.tbc`, `.tmeta`, `.tsfgabi`,
 * `.d.ts`, concrete `tsfg.hir.v1` HIR, AND generic HIR templates (consumable completely
 * detached after original `.ts` sources are deleted!).
 */
export function sealLocalPackage(pkgSpec) {
  const genericTemplates = [...(pkgSpec.genericTemplates ?? [])].sort((a, b) => a.name.localeCompare(b.name));
  const genericTemplatesDigest = sha256(Buffer.from(canonical(genericTemplates), 'utf8'));
  const payload = {
    abiBase64: Buffer.from(pkgSpec.abiBytes).toString('base64'),
    abiHash: pkgSpec.abiHash,
    bytecodeBase64: Buffer.from(pkgSpec.bytecodeBytes).toString('base64'),
    contractSetId: contractSetId(),
    dtsDeclarations: pkgSpec.dtsDeclarations,
    exports: [...new Set(pkgSpec.exports ?? [])].sort(),
    format: 'tsfg.package',
    formatVersion: 1,
    genericTemplates,
    genericTemplatesDigest,
    hirProgram: pkgSpec.hirProgram ?? null,
    name: pkgSpec.name,
    target: WINDOWS_X64_TARGET,
    tmetaBase64: Buffer.from(pkgSpec.tmetaBytes).toString('base64'),
    version: pkgSpec.version,
    zigBindings: pkgSpec.zigBindings,
  };
  const payloadText = canonical(payload);
  const digest = sha256(Buffer.from(payloadText, 'utf8'));
  const envelope = {
    digest,
    family: 'tsfg.package',
    payload: payloadText,
    version: 1,
  };
  return {
    bytes: Buffer.from(canonical(envelope), 'utf8'),
    digest,
    payload,
  };
}

/**
 * Load & strictly verify a local precompiled `.tpkg` archive completely detached from source files.
 */
export function loadLocalPackage(rawBytes, expected = {}) {
  let env;
  try {
    env = JSON.parse(Buffer.from(rawBytes).toString('utf8'));
  } catch {
    throw new TypeError('r12-tpkg-malformed: invalid JSON envelope');
  }
  if (env.family !== 'tsfg.package' || env.version !== 1 || typeof env.payload !== 'string') {
    throw new TypeError('r12-tpkg-version: unsupported .tpkg format or version');
  }
  const actualDigest = sha256(Buffer.from(env.payload, 'utf8'));
  if (actualDigest !== env.digest) {
    throw new TypeError(`r12-tpkg-tampered: digest mismatch (${actualDigest} !== ${env.digest})`);
  }
  const payload = JSON.parse(env.payload);
  if (payload.target?.target !== WINDOWS_X64_TARGET.target) {
    throw new TypeError(`r12-tpkg-target: incompatible target ${payload.target?.target}`);
  }
  if (expected.contractSetId && payload.contractSetId !== expected.contractSetId) {
    throw new TypeError('r12-tpkg-contract-set: incompatible contractSetId');
  }
  if (expected.abiHash && payload.abiHash !== expected.abiHash) {
    throw new TypeError('r12-tpkg-abi-mismatch: incompatible ABI hash');
  }

  const abiBytes = Buffer.from(payload.abiBase64, 'base64');
  const tmetaBytes = Buffer.from(payload.tmetaBase64, 'base64');
  const bytecodeBytes = Buffer.from(payload.bytecodeBase64, 'base64');
  validateAbiArtifact(abiBytes, { abiHash: payload.abiHash });
  validateTmetaArtifact(tmetaBytes, { abiHash: payload.abiHash });
  if (bytecodeBytes.subarray(0, 8).toString('ascii') !== 'TSFGR05B') {
    throw new TypeError('r12-tpkg-bad-bytecode: invalid TSFGR05B magic inside package');
  }

  const genericTemplates = Array.isArray(payload.genericTemplates) ? payload.genericTemplates : [];
  if (payload.genericTemplatesDigest) {
    const actualTmplDigest = sha256(Buffer.from(canonical(genericTemplates), 'utf8'));
    if (actualTmplDigest !== payload.genericTemplatesDigest) {
      throw new TypeError('r12-tpkg-tampered: genericTemplatesDigest mismatch');
    }
  }
  for (const tmpl of genericTemplates) {
    if (!tmpl.name || !tmpl.hirTemplate || !Array.isArray(tmpl.typeParams)) {
      throw new TypeError(`r12-tpkg-generic-invalid: malformed generic HIR template '${tmpl?.name}'`);
    }
  }

  return {
    abiBytes,
    abiHash: payload.abiHash,
    bytecodeBytes,
    digest: env.digest,
    dtsDeclarations: payload.dtsDeclarations,
    exports: payload.exports,
    genericTemplates,
    hirProgram: payload.hirProgram ?? null,
    name: payload.name,
    tmetaBytes,
    version: payload.version,
    zigBindings: payload.zigBindings,
  };
}

/**
 * Build a tsfg project from `tsfg.project.json` with deterministic incremental caching.
 * Clean build and incremental build ALWAYS produce byte-identical artifacts!
 * Real `.ts` sources compile through Go Frontend (`--tsfg-hir-v1` + `--program-facts-io-v3`)
 * -> HIR -> Core MLIR -> `TSFGR05B`, preserving consumer sources untouched and respecting
 * declared entry ordering (`manifest.entryFile` or first declared entry in `manifest.entries`).
 */
export async function buildTsfgProject(projectDir, opts = {}) {
  const outDir = opts.outDir ?? path.join(projectDir, 'dist');
  const cacheDir = opts.cacheDir ?? path.join(projectDir, '.tsfg-cache');
  const manifestPath = path.join(projectDir, 'tsfg.project.json');
  const manifest = JSON.parse(await readFile(manifestPath, 'utf8'));

  // 1. Read & verify all `.ts` entry sources in DECLARED order (NEVER alphabetically sort to pick primary!)
  const resolvedRoot = path.resolve(projectDir);
  const sources = [];
  const seenRel = new Set();
  for (const rel of manifest.entries ?? []) {
    const normRel = rel.replace(/\\/g, '/');
    if (seenRel.has(normRel)) continue;
    seenRel.add(normRel);
    const abs = path.resolve(projectDir, rel);
    if (!abs.startsWith(resolvedRoot + path.sep)) {
      throw new TypeError(`r12-path-escape: entry '${rel}' escapes project root`);
    }
    const text = await readFile(abs, 'utf8');
    const diags = checkSourceTsfgCompliance(rel, text);
    if (diags.length > 0) {
      throw new TypeError(`r12-build-diagnostics: ${diags.map((d) => `${d.code}@${d.file}:${d.line}`).join(', ')}`);
    }
    sources.push({ rel: normRel, abs, sha256: sha256(Buffer.from(text, 'utf8')), text });
  }

  // Primary entry respects `manifest.entryFile`, else first declared entry in `manifest.entries`!
  let primarySource = sources[0] ?? null;
  if (manifest.entryFile) {
    const want = manifest.entryFile.replace(/\\/g, '/');
    const found = sources.find((s) => s.rel === want);
    if (!found) {
      throw new TypeError(`r12-entry-missing: entryFile '${manifest.entryFile}' not found in manifest.entries`);
    }
    primarySource = found;
  }

  // 2. Load & verify any precompiled `.tpkg` dependencies (completely detached from dependency sources!)
  const loadedDeps = [];
  const loadedPkgRecords = [];
  const depHirVirtualFiles = [];
  const depRewriteSpecs = [];
  for (const dep of [...(manifest.dependencies ?? [])].sort((a, b) => a.name.localeCompare(b.name))) {
    const pkgPath = path.isAbsolute(dep.packagePath) ? dep.packagePath : path.resolve(projectDir, dep.packagePath);
    const raw = await readFile(pkgPath);
    const loaded = loadLocalPackage(raw, {
      abiHash: dep.expectedAbiHash,
      contractSetId: contractSetId(),
    });
    loadedDeps.push({
      name: dep.name,
      digest: loaded.digest,
      abiHash: loaded.abiHash,
      exports: loaded.exports,
      dtsDeclarations: loaded.dtsDeclarations,
      genericTemplates: loaded.genericTemplates.map((t) => t.name),
    });
    const safeName = dep.name.replace(/[^a-zA-Z0-9_]/g, '_');
    const virtualPath = `/src/__tpkg_${safeName}.ts`;
    const relTarget = `./__tpkg_${safeName}`;
    const hasHirOrGenerics = Boolean(loaded.hirProgram || loaded.genericTemplates.length > 0);
    loadedPkgRecords.push({ depName: dep.name, safeName, virtualPath, relTarget, loaded, hasHirOrGenerics });
    if (hasHirOrGenerics) {
      const materializedFull = materializeDetachedPackageModule(loaded, { includeGenericTemplates: true, forV3: false });
      depHirVirtualFiles.push({ path: virtualPath, content: materializedFull });
      depRewriteSpecs.push({ pkgName: dep.name, relTarget });
    } else if (loaded.dtsDeclarations) {
      depHirVirtualFiles.push({ path: `/src/__tpkg_${safeName}.d.ts`, content: loaded.dtsDeclarations });
    }
  }

  // Auto-extract @component / @system from `.ts` sources when manifest omits them
  const combinedSource = sources.map((s) => s.text).join('\n');
  const extractedEcs = extractEcsFromTsSource(combinedSource);
  const effectiveComponents = manifest.components ?? extractedEcs.components;
  const effectiveSystems = manifest.systems ?? extractedEcs.systems;
  const compileRealTs = !manifest.irProgram && sources.length > 0;

  // 3. Compute canonical incremental cache key (independent of outDir/cacheDir paths!)
  const buildKey = sha256(
    Buffer.from(
      canonical({
        manifest: {
          name: manifest.name,
          version: manifest.version,
          entryFile: primarySource?.rel ?? null,
          entryFunction: manifest.entryFunction ?? null,
          components: effectiveComponents,
          systems: effectiveSystems,
          abiFunctions: manifest.abiFunctions ?? [],
          irProgram: manifest.irProgram ?? null,
          compileRealTs,
        },
        sources: [...sources]
          .sort((a, b) => a.rel.localeCompare(b.rel))
          .map((s) => ({ rel: s.rel, sha256: s.sha256 })),
        deps: loadedDeps.map((d) => ({
          name: d.name,
          digest: d.digest,
          abiHash: d.abiHash,
          exports: d.exports,
          genericTemplates: d.genericTemplates,
        })),
        target: WINDOWS_X64_TARGET,
      }),
    ),
  );

  await mkdir(outDir, { recursive: true });
  await mkdir(cacheDir, { recursive: true });
  const cacheFile = path.join(cacheDir, `${buildKey.slice(7, 23)}.json`);

  let cacheHit = false;
  let outputs;
  if (!opts.clean) {
    try {
      const cached = JSON.parse(await readFile(cacheFile, 'utf8'));
      if (cached.buildKey === buildKey) {
        cacheHit = true;
        outputs = {
          abiBytes: Buffer.from(cached.abiBase64, 'base64'),
          abiHash: cached.abiHash,
          tmetaBytes: Buffer.from(cached.tmetaBase64, 'base64'),
          bytecodeBytes: Buffer.from(cached.bytecodeBase64, 'base64'),
          tpkgBytes: Buffer.from(cached.tpkgBase64, 'base64'),
          zigBindings: cached.zigBindings,
          dtsDeclarations: cached.dtsDeclarations,
          conflictGraph: cached.conflictGraph,
          compiledExports: cached.compiledExports ?? [],
          exportIndices: cached.exportIndices ?? {},
          genericTemplates: cached.genericTemplates ?? [],
          hirProgram: cached.hirProgram ?? null,
          usedRealTsPipeline: Boolean(cached.usedRealTsPipeline),
        };
      }
    } catch {
      // cache miss -> compile cleanly
    }
  }

  if (!outputs) {
    const schemas = compileComponentSchemas(effectiveComponents);
    const conflictGraph = analyzeQueryConflictGraph(effectiveSystems, schemas);

    const abiArtifact = emitAbiArtifact({
      moduleId: sha256(Buffer.from(`mod:${manifest.name}`)),
      types: schemas.map((c) => ({
        kind: 'struct',
        name: c.name,
        fields: c.fields.map((f) => ({ name: f.name, type: f.type })),
      })),
      functions: manifest.abiFunctions ?? [
        { name: 'step_frame', params: [{ name: 'dt_ms', type: 'i32' }, { name: 'flags', type: 'i32' }], returnType: 'i32' },
      ],
    });
    const abiHash = abiArtifact.payload.abiHash;
    const tmetaArtifact = emitEcsTmeta(schemas, conflictGraph, { abiHash });
    const zigBindings = generateZigBindings(abiArtifact.payload);
    const baseDts = generateTsDeclarations(abiArtifact.payload);

    // Rewrite bare `.tpkg` import specifiers for Go `--tsfg-hir-v1` type-checking
    const rewriteBareDepPaths = (text) => {
      let cur = text;
      for (const spec of depRewriteSpecs) {
        const escaped = spec.pkgName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
        cur = cur.replace(new RegExp(`(from\\s+['"])${escaped}(['"])`, 'g'), `$1${spec.relTarget}$2`);
      }
      return cur;
    };

    let bytecodeBytes;
    let compiledExports = [];
    let exportIndices = {};
    let usedRealTsPipeline = false;
    let hirProgram = null;
    let genericTemplates = [];

    if (compileRealTs) {
      const hirSources = sources.map((s) => ({ ...s, text: rewriteBareDepPaths(s.text) }));
      const rootVirtualPath = `/src/${primarySource.rel}`;
      const hirFiles = [
        ...hirSources.map((s) => ({ path: `/src/${s.rel}`, content: s.text })),
        ...depHirVirtualFiles,
      ];

      // 1. Run official Go TypeScript 7.0.2 `--tsfg-hir-v1` for full type/constraint checking & HIR capture!
      const hirResp = compileSourcesToTsfgHirV1(hirFiles, {
        rootFile: rootVirtualPath,
        frontendExe: opts.frontendExe,
      });
      if (hirResp.status === 'ok' && hirResp.program) {
        hirProgram = hirResp.program;
      } else if (depRewriteSpecs.length > 0 && hirResp.diagnostics?.length > 0) {
        const msg = hirResp.diagnostics.map((d) => `${d.code}:${d.message}`).join('; ');
        throw new TypeError(`r12-hir-typecheck-failed: ${msg}`);
      }

      // 2. Extract genuine `tsfg.hir.v1` generic HIR templates for any exported generics in THIS project!
      genericTemplates = extractGenericHirTemplates(hirSources, { frontendExe: opts.frontendExe });

      // 3. Prepare concrete compilation unit WITHOUT roundtripping consumer sources through HIR printing!
      //    - Consumer `.ts` files stay untouched except rewriting bare `.tpkg` import paths & generic specialization tokens.
      //    - Detached `.tpkg` modules are materialized with concrete items + instantiated generic specializations.
      const genericToPkg = new Map(); // templateName -> loadedPkgRecord
      for (const rec of loadedPkgRecords) {
        for (const tmpl of rec.loaded.genericTemplates ?? []) {
          genericToPkg.set(tmpl.name, rec);
        }
      }
      const localGenericNames = new Set(genericTemplates.map((t) => t.name));
      const allGenericNames = new Set([...genericToPkg.keys(), ...localGenericNames]);

      // Track instantiations per dependency package (and local package)
      const specsByDep = new Map(loadedPkgRecords.map((r) => [r.depName, new Map()]));
      const mangledByDepTemplate = new Map(loadedPkgRecords.map((r) => [r.depName, new Map()]));
      const localSpecs = new Map();

      const registerSpecialization = (tmplName, typeArgs) => {
        const key = mangleGenericName(tmplName, typeArgs);
        if (genericToPkg.has(tmplName)) {
          const rec = genericToPkg.get(tmplName);
          const depSpecs = specsByDep.get(rec.depName);
          if (depSpecs.has(key)) return;
          const spec = instantiateGenericTemplate(rec.loaded, tmplName, typeArgs);
          depSpecs.set(key, spec);
          const mMap = mangledByDepTemplate.get(rec.depName);
          if (!mMap.has(tmplName)) mMap.set(tmplName, []);
          mMap.get(tmplName).push(spec.mangledName);

          // Transitively instantiate any nested generic class references inside `spec` (e.g. `unbox<i32>` using `Box<i32>`)!
          const checkNestedType = (tStr) => {
            if (!tStr) return;
            const app = parseGenericTypeApp(String(tStr));
            if (app && app.typeArgs.length > 0 && genericToPkg.has(app.base)) {
              registerSpecialization(app.base, app.typeArgs);
            }
          };
          if (spec.kind === 'function') {
            for (const p of spec.hirFunction.params ?? []) checkNestedType(p.type);
            checkNestedType(spec.hirFunction.returnType);
          } else if (spec.kind === 'class') {
            for (const f of spec.hirType.fields ?? []) checkNestedType(f.type);
          }
        } else if (localGenericNames.has(tmplName)) {
          if (localSpecs.has(key)) return;
          const spec = instantiateGenericTemplate({ name: manifest.name, genericTemplates }, tmplName, typeArgs);
          localSpecs.set(key, spec);
        }
      };

      const rewrittenConsumerTexts = [];
      for (const s of sources) {
        let txt = stripGenericDeclsFromSource(s.text, s.rel);
        if (allGenericNames.size > 0) {
          const rw = rewriteGenericInstantiationsInSource(txt, allGenericNames);
          txt = rw.text;
          for (const d of rw.discovered) {
            registerSpecialization(d.name, d.typeArgs);
          }
        }
        rewrittenConsumerTexts.push({ ...s, text: txt });
      }

      // Append any locally instantiated generic specializations onto primary source (only if local concrete code called local generics)
      if (localSpecs.size > 0) {
        const localMangleSet = new Set(localGenericNames);
        const localSpecLines = [];
        for (const spec of localSpecs.values()) {
          localSpecLines.push(...emitConcreteSpecializationLines(spec, {
            fnNameById: new Map(),
            fnById: new Map(),
            typeNameById: new Map(),
            mangleGenericMap: localMangleSet,
            forV3: true,
            loopSeq: { n: 0 },
          }));
        }
        const pEntry = rewrittenConsumerTexts.find((s) => s.rel === primarySource.rel);
        if (pEntry) pEntry.text = `${pEntry.text.trimEnd()}\n${localSpecLines.join('\n')}\n`;
      }

      const depPlans = loadedPkgRecords
        .filter((r) => r.hasHirOrGenerics)
        .map((r) => ({
          pkgName: r.depName,
          relTarget: r.relTarget,
          genericNameSet: new Set((r.loaded.genericTemplates ?? []).map((t) => t.name)),
          mangledByTemplate: mangledByDepTemplate.get(r.depName),
        }));

      const concreteConsumerFiles = rewrittenConsumerTexts.map((s) => ({
        path: `/src/${s.rel}`,
        content: rewriteDepImportsForConcrete(s.text, depPlans),
      }));

      const buildConcreteDepFiles = (forV3Flag) => loadedPkgRecords
        .filter((r) => r.hasHirOrGenerics)
        .map((r) => {
          const depMangleSet = new Set((r.loaded.genericTemplates ?? []).map((t) => t.name));
          const specs = [...specsByDep.get(r.depName).values()];
          const content = materializeDetachedPackageModule(r.loaded, {
            includeGenericTemplates: false,
            concreteSpecializations: specs,
            mangleGenericMap: depMangleSet,
            forV3: forV3Flag,
          });
          return { path: r.virtualPath, content };
        });

      const primaryConcrete = concreteConsumerFiles.find((f) => f.path === rootVirtualPath);
      const detectedExports = extractConcreteExportedFunctions(primarySource.text, primarySource.rel);
      const entryNames = manifest.entryFunction
        ? [manifest.entryFunction]
        : detectedExports.length > 0
          ? detectedExports
          : ['main'];

      // Handle generic-only libraries with zero concrete exported functions cleanly
      if (detectedExports.length === 0 && !manifest.entryFunction && genericTemplates.length > 0 && primaryConcrete) {
        primaryConcrete.content = `${primaryConcrete.content.trimEnd()}\nexport function __tpkg_generic_lib_marker(): i32 { return 0; }\n`;
        entryNames.splice(0, entryNames.length, '__tpkg_generic_lib_marker');
      }

      const compileOpts = {
        rootFile: rootVirtualPath,
        entries: entryNames,
        entry: entryNames[0],
        abiHash,
        moduleId: sha256(Buffer.from(`mod:${manifest.name}`)),
        staticSchemaHash: tmetaArtifact.payload.reflectionDigest,
        optimize: opts.profile === 'release',
      };

      // Compile consumer's UNTOUCHED `.ts` files alongside materialized detached `.tpkg` modules!
      let compiled;
      try {
        compiled = compileTsFilesToCoreAndR05(
          [...concreteConsumerFiles, ...buildConcreteDepFiles(false)],
          compileOpts,
        );
      } catch (firstErr) {
        const msg = String(firstErr?.message ?? firstErr);
        const isLegacyV3LoopLimitation =
          msg.includes('ts-canonical-lower') || msg.includes('r03-array-facts-capability');
        if (!isLegacyV3LoopLimitation) throw firstErr;
        // Legacy `--program-facts-io-v3` fallback when `for` loops or `interface` decls appear without offline `typescript`:
        // strip top-level `interface` decls and desugar ONLY `for` headers in-place (leaving all other consumer code untouched!).
        const v3ConsumerFiles = concreteConsumerFiles.map((f) => ({
          path: f.path,
          content: desugarForLoopsForV3(stripInterfaceDeclsForV3(f.content, f.path)),
        }));
        compiled = compileTsFilesToCoreAndR05(
          [...v3ConsumerFiles, ...buildConcreteDepFiles(true)],
          { ...compileOpts, disableCanonicalLower: true },
        );
      }

      bytecodeBytes = compiled.bytes;
      compiledExports = [...compiled.exportsByName.keys()].sort();
      exportIndices = Object.fromEntries([...compiled.exportsByName.entries()].sort((a, b) => a[0].localeCompare(b[0])));
      usedRealTsPipeline = true;
    } else {
      const irProg = manifest.irProgram ?? {
        name: 'step_frame',
        returnType: 'i32',
        ops: [
          { op: 'tsfg.fuel' },
          { op: 'tsfg.add_i32', result: 'r0', operands: ['a', 'b'] },
          { op: 'tsfg.return', operands: ['r0'] },
        ],
      };
      const bcMod = {
        abiHash,
        functions: [
          {
            functionId: sha256(Buffer.from(`fn:${manifest.name}:${irProg.name}`)),
            name: irProg.name,
            returnType: irProg.returnType,
            params: [{ name: 'a', type: irProg.returnType }, { name: 'b', type: irProg.returnType }],
            ops: irProg.ops[0]?.op === 'tsfg.fuel' ? irProg.ops : [{ op: 'tsfg.fuel' }, ...irProg.ops],
          },
        ],
      };
      bytecodeBytes = encodeDialectToR05Bytecode(bcMod);
      compiledExports = [irProg.name];
      exportIndices = { [irProg.name]: 0 };
    }

    const dtsDeclarations = buildCombinedPackageDts(baseDts, hirProgram, genericTemplates);

    const pkg = sealLocalPackage({
      name: manifest.name,
      version: manifest.version,
      abiHash,
      abiBytes: abiArtifact.bytes,
      tmetaBytes: tmetaArtifact.bytes,
      bytecodeBytes,
      exports: [...new Set([...compiledExports, ...genericTemplates.map((t) => t.name), ...schemas.map((s) => s.name)])],
      zigBindings,
      dtsDeclarations,
      hirProgram,
      genericTemplates,
    });

    outputs = {
      abiBytes: abiArtifact.bytes,
      abiHash,
      tmetaBytes: tmetaArtifact.bytes,
      bytecodeBytes,
      tpkgBytes: pkg.bytes,
      zigBindings,
      dtsDeclarations,
      conflictGraph,
      compiledExports,
      exportIndices,
      genericTemplates,
      hirProgram,
      usedRealTsPipeline,
    };

    await writeFile(
      cacheFile,
      canonical({
        buildKey,
        abiBase64: outputs.abiBytes.toString('base64'),
        abiHash: outputs.abiHash,
        tmetaBase64: outputs.tmetaBytes.toString('base64'),
        bytecodeBase64: outputs.bytecodeBytes.toString('base64'),
        tpkgBase64: outputs.tpkgBytes.toString('base64'),
        zigBindings: outputs.zigBindings,
        dtsDeclarations: outputs.dtsDeclarations,
        conflictGraph: outputs.conflictGraph,
        compiledExports: outputs.compiledExports,
        exportIndices: outputs.exportIndices,
        genericTemplates: outputs.genericTemplates,
        hirProgram: outputs.hirProgram,
        usedRealTsPipeline: outputs.usedRealTsPipeline,
      }),
      'utf8',
    );
  }

  // Write deterministic outputs to `outDir`
  const paths = {
    abiPath: path.join(outDir, `${manifest.name}.tsfgabi`),
    tmetaPath: path.join(outDir, `${manifest.name}.tmeta`),
    bytecodePath: path.join(outDir, `${manifest.name}.tbc`),
    tpkgPath: path.join(outDir, `${manifest.name}.tpkg`),
    zigBindingsPath: path.join(outDir, `${manifest.name}_abi.zig`),
    dtsPath: path.join(outDir, `${manifest.name}.d.ts`),
    aotPath: null,
    pdbPath: null,
  };
  await Promise.all([
    writeFile(paths.abiPath, outputs.abiBytes),
    writeFile(paths.tmetaPath, outputs.tmetaBytes),
    writeFile(paths.bytecodePath, outputs.bytecodeBytes),
    writeFile(paths.tpkgPath, outputs.tpkgBytes),
    writeFile(paths.zigBindingsPath, outputs.zigBindings, 'utf8'),
    writeFile(paths.dtsPath, outputs.dtsDeclarations, 'utf8'),
  ]);

  // Optional native Windows x64 AOT binary + detached PDB emission!
  let aotArtifact = null;
  if ((opts.emitAot || manifest.emitAot) && primarySource) {
    const detectedExports = extractConcreteExportedFunctions(primarySource.text, primarySource.rel);
    const entryNames = manifest.entryFunction
      ? [manifest.entryFunction]
      : detectedExports.length > 0
        ? detectedExports
        : ['main'];
    const aotMode = opts.aotMode ?? manifest.aotMode ?? 'exe';
    aotArtifact = await compileTsToWindowsAot(primarySource.abs, {
      isFile: true,
      entries: entryNames,
      entry: entryNames[0],
      mode: aotMode,
      profile: opts.profile ?? 'release',
      tag: manifest.name,
      outDir,
      outPath: path.join(outDir, `${manifest.name}.${aotMode}`),
      emitPdb: true,
    });
    paths.aotPath = aotArtifact.outPath;
    paths.pdbPath = aotArtifact.pdbPath;
  }

  const outputDigest = sha256(
    Buffer.concat([
      outputs.abiBytes,
      outputs.tmetaBytes,
      outputs.bytecodeBytes,
      outputs.tpkgBytes,
      Buffer.from(outputs.zigBindings, 'utf8'),
    ]),
  );

  return {
    aotArtifact,
    buildKey,
    cacheHit,
    loadedDeps,
    outputDigest,
    outputs,
    paths,
  };
}
