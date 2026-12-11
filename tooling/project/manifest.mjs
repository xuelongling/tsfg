// SPDX-License-Identifier: MIT
// Project Manifest Loader, Source Compliance Checker, and Balanced TypeScript Declaration Scanner.
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { sha256 } from '../../compiler/tsfg-identity.mjs';

const FORBIDDEN_SOURCE_PATTERNS = [
  { code: 'r02b-forbid-any', re: /:\s*any\b|\bas\s+any\b/, msg: '`any` type is forbidden in tsfg' },
  { code: 'r02b-forbid-eval', re: /\beval\s*\(|new\s+Function\s*\(/, msg: 'dynamic eval/Function is forbidden in tsfg' },
  { code: 'r02b-forbid-js-import', re: /from\s+['"][^'"]+\.(?:m?js|cjs)['"]/, msg: 'JS module imports are forbidden in tsfg' },
  { code: 'r02b-forbid-proxy', re: /\bnew\s+Proxy\s*\(/, msg: 'Proxy is forbidden in tsfg' },
];

export const FORBIDDEN_GENERIC_TYPE_ARGS = new Set(['any', 'unknown', 'Function', 'Object', 'object']);

export const PRIMITIVE_SCALAR_TYPES = new Set([
  'i8', 'i16', 'i32', 'i64', 'isize',
  'u8', 'u16', 'u32', 'u64', 'usize',
  'f16', 'f32', 'f64', 'number',
  'bool', 'boolean', 'string', 'void', 'undefined', 'null',
]);

export const INT_SCALAR_TYPES = new Set([
  'i8', 'i16', 'i32', 'i64', 'isize',
  'u8', 'u16', 'u32', 'u64', 'usize',
]);

export const FLOAT_SCALAR_TYPES = new Set(['f16', 'f32', 'f64', 'number']);
export const VALID_REFLECTION_MODES = new Set(['full', 'stripped']);

export function resolveProjectReflectionMode(manifest, opts = {}) {
  const manifestMode = manifest?.reflection;
  if (manifestMode !== undefined && !VALID_REFLECTION_MODES.has(manifestMode)) {
    throw new TypeError(`r12-manifest-reflection: invalid manifest reflection '${manifestMode}' (expected 'full' or 'stripped')`);
  }
  const overrideMode = opts.stripReflection ? 'stripped' : opts.reflectionMode;
  if (overrideMode !== undefined && !VALID_REFLECTION_MODES.has(overrideMode)) {
    throw new TypeError(`r12-manifest-reflection: invalid reflection mode '${overrideMode}' (expected 'full' or 'stripped')`);
  }
  return overrideMode ?? manifestMode ?? 'full';
}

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

export function skipStringOrComment(text, pos) {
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

export function skipWsAndComments(text, pos) {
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

export function readIdentAt(text, pos) {
  const m = text.slice(pos).match(/^[A-Za-z_$]\w*/);
  if (!m) return null;
  return { value: m[0], start: pos, end: pos + m[0].length };
}

/**
 * Scan balanced delimiter pair (`<...>`, `(...)`, `{...}`, `[...]`) starting at `openPos`,
 * skipping strings/comments and ignoring `=>` arrows inside angle-bracket type lists.
 */
export function readBalanced(text, openPos, openCh, closeCh) {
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

export function splitTopLevelBy(str, sepChar) {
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

export function splitTopLevelCommas(str) {
  return splitTopLevelBy(str, ',');
}

export function findTopLevelChar(str, targetChar) {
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

export function parseGenericTypeApp(typeStr) {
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

export function mangleGenericName(baseName, typeArgs) {
  return `${baseName}__${typeArgs.map((a) => String(a).trim().replace(/[^A-Za-z0-9_]/g, '_')).join('__')}`;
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
    const mods = new Set();
    let id = readIdentAt(bodyText, i);
    while (id && ['public', 'private', 'protected', 'readonly', 'static', 'override', 'abstract', 'get', 'set'].includes(id.value)) {
      const after = skipWsAndComments(bodyText, id.end);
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
 * Balanced top-level TypeScript declaration scanner.
 * Parses nested `<...>` constraints, `extends`/`implements` clauses, generic & concrete
 * functions/classes/interfaces, and exact source span ranges.
 */
export function scanTopLevelDecls(sourceText, moduleRel) {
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

export function extractConcreteExportedFunctions(sourceText, moduleRel = 'main.ts') {
  const decls = scanTopLevelDecls(sourceText, moduleRel);
  return [...new Set(
    decls
      .filter((d) => d.kind === 'function' && d.exported && d.typeParams.length === 0)
      .map((d) => d.name),
  )].sort();
}

/**
 * Load `tsfg.project.json`, validate all entry paths & source compliance, and resolve the primary entry.
 */
export async function loadProjectManifestAndSources(projectDir) {
  const manifestPath = path.join(projectDir, 'tsfg.project.json');
  const manifest = JSON.parse(await readFile(manifestPath, 'utf8'));
  resolveProjectReflectionMode(manifest);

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

  let primarySource = sources[0] ?? null;
  if (manifest.entryFile) {
    const want = manifest.entryFile.replace(/\\/g, '/');
    const found = sources.find((s) => s.rel === want);
    if (!found) {
      throw new TypeError(`r12-entry-missing: entryFile '${manifest.entryFile}' not found in manifest.entries`);
    }
    primarySource = found;
  }

  const effectPolicies = normalizeEffectPolicies(manifest.effectPolicies);
  const normalizedManifest = effectPolicies.length > 0 ? { ...manifest, effectPolicies } : manifest;

  return { manifest: normalizedManifest, sources, primarySource };
}

const VALID_FORBIDDEN_EFFECTS = new Set(['heap_alloc', 'gc_touch', 'host_io']);

export const EFFECT_TO_DIAG_CODE = Object.freeze({
  heap_alloc: 'r03-effect-no-alloc',
  gc_touch: 'r03-effect-no-gc',
  host_io: 'r03-effect-no-host-io',
});

export const MARKER_TO_FORBIDDEN_EFFECT = Object.freeze({
  no_alloc: 'heap_alloc',
  no_gc: 'gc_touch',
  no_host_io: 'host_io',
});

export function effectViolatesForbidden(effectSet, forbidEff) {
  if (!effectSet) return false;
  if (effectSet.has(forbidEff)) return true;
  if (forbidEff === 'gc_touch' && effectSet.has('heap_alloc')) return true;
  return false;
}

export function normalizeEffectPolicies(rawPolicies) {
  if (rawPolicies === undefined || rawPolicies === null) return [];
  if (!Array.isArray(rawPolicies)) {
    throw new TypeError('r12-invalid-effect-policy: effectPolicies must be an array');
  }
  const normalized = [];
  for (let i = 0; i < rawPolicies.length; i++) {
    const item = rawPolicies[i];
    if (!item || typeof item !== 'object' || typeof item.entry !== 'string' || item.entry.trim().length === 0) {
      throw new TypeError(`r12-invalid-effect-policy: effectPolicies[${i}].entry must be a non-empty string`);
    }
    if (!Array.isArray(item.forbid) || item.forbid.length === 0) {
      throw new TypeError(`r12-invalid-effect-policy: effectPolicies[${i}].forbid must be a non-empty array`);
    }
    const forbid = [];
    for (const eff of item.forbid) {
      if (typeof eff !== 'string' || !VALID_FORBIDDEN_EFFECTS.has(eff)) {
        throw new TypeError(
          `r12-invalid-effect-policy: unsupported forbidden effect '${String(eff)}' in effectPolicies[${i}] (expected heap_alloc|gc_touch|host_io)`,
        );
      }
      if (!forbid.includes(eff)) forbid.push(eff);
    }
    normalized.push({ entry: item.entry.trim(), forbid });
  }
  return normalized;
}

export function extractExportEffectsFromHir(hirProgram) {
  if (!hirProgram || !Array.isArray(hirProgram.functions)) return {};
  const entries = [];
  for (const fn of hirProgram.functions) {
    if (!fn || !fn.exported || !fn.name) continue;
    entries.push([fn.name, [...new Set(fn.effects ?? [])].sort()]);
  }
  entries.sort((a, b) => a[0].localeCompare(b[0]));
  return Object.fromEntries(entries);
}

const ALLOC_ARR_OPS = new Set(['push', 'unshift', 'splice', 'slice', 'concat', 'map', 'filter', 'join', 'set_length', 'sort']);
const ALLOC_STR_OPS = new Set([
  'concat', 'to_string', 'slice', 'substring', 'repeat', 'trim', 'toUpperCase', 'toLowerCase',
  'split', 'padStart', 'padEnd', 'replace', 'replaceAll', 'charAt', 'index',
]);
const ALLOC_MAP_OPS = new Set(['new', 'set', 'keys', 'values', 'entries']);
const ALLOC_SET_OPS = new Set(['new', 'add', 'keys', 'values', 'entries']);
const VALUE_VIEW_PREFIXES = [
  'Span<', 'ReadSpan<', 'Handle<', 'Query<', 'StorageBuffer<', 'StorageReadBuffer<', 'UniformBuffer<',
];
const MANAGED_CONTAINER_PREFIXES = ['Array<', 'ReadonlyArray<', 'Map<', 'ReadonlyMap<', 'Set<', 'ReadonlySet<', '['];

function stripReadonlyPrefix(ty) {
  if (typeof ty !== 'string') return '';
  if (ty.startsWith('ro:deep:')) return ty.slice(8);
  if (ty.startsWith('ro:')) return ty.slice(3);
  return ty;
}

function splitUnionTopLevel(ty) {
  if (typeof ty !== 'string' || !ty.includes('|')) return [ty ? ty.trim() : ''];
  const parts = [];
  let depth = 0;
  let start = 0;
  for (let i = 0; i < ty.length; i++) {
    const ch = ty[i];
    if (ch === '<' || ch === '(' || ch === '[') depth++;
    else if (ch === '>' || ch === ')' || ch === ']') depth--;
    else if (ch === '|' && depth === 0) {
      const part = ty.slice(start, i).trim();
      if (part) parts.push(part);
      start = i + 1;
    }
  }
  const tail = ty.slice(start).trim();
  if (tail) parts.push(tail);
  return parts.length > 0 ? parts : [ty.trim()];
}

function nonNullishUnionArms(ty) {
  return splitUnionTopLevel(ty).filter((arm) => arm && arm !== 'null' && arm !== 'undefined');
}

function isMapOrSetType(ty) {
  if (!ty) return false;
  for (const arm of nonNullishUnionArms(ty)) {
    const clean = stripReadonlyPrefix(arm);
    if (
      clean.startsWith('Map<') || clean.startsWith('ReadonlyMap<') ||
      clean.startsWith('Set<') || clean.startsWith('ReadonlySet<')
    ) {
      return true;
    }
  }
  return false;
}

function isValueStructType(ty, typeById) {
  if (!ty) return false;
  const td = typeById.get(stripReadonlyPrefix(ty));
  return Boolean(td && (td.kind === 'value' || td.kind === 'component'));
}

function isManagedHeapRefType(ty, typeById) {
  if (
    !ty || ty === 'void' || ty === 'never' || ty === 'null' || ty === 'undefined' ||
    ty === 'bool' || ty === 'boolean' || ty === 'StringView'
  ) {
    return false;
  }
  const parts = splitUnionTopLevel(ty);
  if (parts.length > 1) return parts.some((p) => isManagedHeapRefType(p, typeById));
  const clean = stripReadonlyPrefix(parts[0]);
  if (clean === 'string' || clean === 'unknown') return true;
  if (
    !clean || clean === 'void' || clean === 'never' || clean === 'null' || clean === 'undefined' ||
    clean === 'StringView' || PRIMITIVE_SCALAR_TYPES.has(clean)
  ) {
    return false;
  }
  if (VALUE_VIEW_PREFIXES.some((p) => clean.startsWith(p))) return false;
  if (MANAGED_CONTAINER_PREFIXES.some((p) => clean.startsWith(p))) return true;
  if (clean.startsWith('fn(') || clean.includes('=>')) return true;
  const td = typeById.get(clean);
  if (td) return td.kind !== 'value' && td.kind !== 'component';
  return true;
}

function resolveFieldTypeOnReceiver(recvType, fieldName, typeById) {
  if (!recvType || !fieldName) return '';
  for (const arm of nonNullishUnionArms(recvType)) {
    let td = typeById.get(stripReadonlyPrefix(arm));
    while (td) {
      for (const f of td.fields ?? []) {
        if (f?.name === fieldName) return f.type ?? '';
      }
      td = td.baseClass ? typeById.get(td.baseClass) : undefined;
    }
  }
  return '';
}

function resolveContainerElemType(recvType) {
  if (!recvType) return '';
  for (const arm of nonNullishUnionArms(recvType)) {
    const clean = stripReadonlyPrefix(arm);
    for (const prefix of ['Array<', 'ReadonlyArray<', 'Span<', 'ReadSpan<']) {
      if (clean.startsWith(prefix) && clean.endsWith('>')) {
        return clean.slice(prefix.length, -1).trim();
      }
    }
    if (clean.endsWith('[]')) return clean.slice(0, -2).trim();
  }
  return '';
}

function collectFnBodyCallsAndDirectEffects(fn, typeById, fnById, pkgExportById) {
  const calls = new Set(Array.isArray(fn.directCalls) ? fn.directCalls : []);
  const direct = new Set();
  const addAlloc = () => {
    direct.add('heap_alloc');
    direct.add('gc_touch');
  };
  if (typeof fn.id === 'string' && fn.id.startsWith('extern:') && !pkgExportById.has(fn.id)) {
    direct.add('host_io');
  }
  if (fn.needsEnv || (Array.isArray(fn.ownEnvSlots) && fn.ownEnvSlots.length > 0)) {
    addAlloc();
  }
  const recordTarget = (target) => {
    if (typeof target !== 'string' || !target) return;
    if (target.startsWith('extern:')) {
      if (pkgExportById.has(target)) calls.add(target);
      else direct.add('host_io');
    } else if (!target.startsWith('builtin:')) {
      calls.add(target);
    }
  };
  const walk = (node) => {
    if (!node || typeof node !== 'object') return;
    if (Array.isArray(node)) {
      for (const item of node) walk(item);
      return;
    }
    const kind = node.kind;
    if (kind === 'throw') {
      direct.add('gc_touch');
    } else if (
      kind === 'for' || kind === 'while' || kind === 'do_while' ||
      kind === 'for_of' || kind === 'ecs_for_query'
    ) {
      if (node.freshEnv) addAlloc();
      if (kind === 'for_of' && node.expr && isMapOrSetType(node.expr.type)) addAlloc();
    } else if (kind === 'var') {
      if (node.expr && isValueStructType(node.expr.type, typeById) && isManagedHeapRefType(node.type, typeById)) {
        addAlloc();
      }
    } else if (kind === 'return') {
      if (node.expr && isValueStructType(node.expr.type, typeById) && isManagedHeapRefType(fn.returnType, typeById)) {
        addAlloc();
      }
    } else if (kind === 'new') {
      recordTarget(node.target);
      const typeId = node.ownerType || node.type || '';
      const td = typeById.get(typeId);
      if (!td || (td.kind !== 'value' && td.kind !== 'component')) addAlloc();
    } else if (kind === 'array_lit' || kind === 'tuple_lit' || kind === 'object_lit' || kind === 'closure') {
      addAlloc();
    } else if (kind === 'fn_ref') {
      addAlloc();
      recordTarget(node.target);
    } else if (kind === 'call') {
      recordTarget(node.target);
      if (node.name === 'String') addAlloc();
      const callee = fnById.get(node.target);
      if (callee && Array.isArray(callee.captures) && callee.captures.length > 0) addAlloc();
    } else if (kind === 'method_call' || kind === 'super_method' || kind === 'super_ctor') {
      recordTarget(node.target);
    } else if (kind === 'arr_op') {
      if (ALLOC_ARR_OPS.has(node.op)) addAlloc();
      else if (node.op === 'fill' && Array.isArray(node.args) && node.args[0] && isManagedHeapRefType(node.args[0].type, typeById)) {
        direct.add('gc_touch');
      }
    } else if (kind === 'map_op' && ALLOC_MAP_OPS.has(node.op)) {
      addAlloc();
    } else if (kind === 'set_op' && ALLOC_SET_OPS.has(node.op)) {
      addAlloc();
    } else if (kind === 'str_op' && ALLOC_STR_OPS.has(node.op)) {
      addAlloc();
    } else if (kind === 'string_view' && (node.op === 'from_string_lossy' || node.op === 'to_string')) {
      addAlloc();
    } else if (kind === 'prop_set') {
      if (node.receiver && isManagedHeapRefType(node.receiver.type, typeById)) {
        const fieldTy = resolveFieldTypeOnReceiver(node.receiver.type, node.name, typeById);
        const rhsTy = node.right?.type ?? '';
        if (isManagedHeapRefType(fieldTy, typeById) || isManagedHeapRefType(rhsTy, typeById)) {
          direct.add('gc_touch');
        }
      }
    } else if (kind === 'elem_set') {
      if (node.receiver) {
        const elemTy = resolveContainerElemType(node.receiver.type);
        const rhsTy = node.right?.type ?? '';
        if (isManagedHeapRefType(elemTy, typeById) || isManagedHeapRefType(rhsTy, typeById)) {
          direct.add('gc_touch');
        }
      }
    } else if (kind === 'cast') {
      if (node.left && isValueStructType(node.left.type, typeById) && isManagedHeapRefType(node.type, typeById)) {
        addAlloc();
      }
    } else if (kind === 'assign') {
      if (node.left && node.right && isValueStructType(node.right.type, typeById) && isManagedHeapRefType(node.left.type, typeById)) {
        addAlloc();
      }
    } else if (kind === 'seq' && typeof node.op === 'string' && node.op.startsWith('console.')) {
      direct.add('host_io');
    }
    for (const v of Object.values(node)) walk(v);
  };
  walk(fn.body);
  return { calls: [...calls].sort(), direct };
}

export function evaluateHirEffectPolicies(hirProgram, rawPolicies = [], loadedPkgRecords = []) {
  const policies = normalizeEffectPolicies(rawPolicies);
  const fns = Array.isArray(hirProgram?.functions) ? hirProgram.functions : [];
  const typeById = new Map((hirProgram?.types ?? []).map((t) => [t.id, t]));
  const fnById = new Map();
  const fnByName = new Map();
  for (const fn of fns) {
    if (!fn?.id) continue;
    fnById.set(fn.id, fn);
    if (fn.name && !fnByName.has(fn.name)) fnByName.set(fn.name, fn);
  }

  /** @type {Map<string, { label: string, effects: Set<string> }>} */
  const pkgExportById = new Map();
  for (const rec of loadedPkgRecords ?? []) {
    const expMap = rec?.loaded?.exportEffects ?? rec?.exportEffects ?? {};
    const safeName = rec?.safeName ?? String(rec?.depName ?? rec?.name ?? '').replace(/[^a-zA-Z0-9_]/g, '_');
    const pkgName = rec?.depName ?? rec?.name ?? safeName;
    for (const [expName, effs] of Object.entries(expMap)) {
      const effSet = new Set(Array.isArray(effs) ? effs : []);
      const entry = { label: `${pkgName}.${expName}`, effects: effSet };
      pkgExportById.set(`extern:/src/__tpkg_${safeName}.d.ts:${expName}`, entry);
      pkgExportById.set(`fn:/src/__tpkg_${safeName}.ts:${expName}`, entry);
    }
  }

  /** @type {Map<string, string[]>} */
  const edges = new Map();
  /** @type {Map<string, Set<string>>} */
  const directEffects = new Map();
  /** @type {Map<string, Set<string>>} */
  const transEffects = new Map();
  /** @type {Map<string, string>} */
  const labelById = new Map();

  for (const [extId, info] of pkgExportById.entries()) {
    edges.set(extId, []);
    directEffects.set(extId, new Set(info.effects));
    transEffects.set(extId, new Set(info.effects));
    labelById.set(extId, info.label);
  }

  for (const fn of fns) {
    const { calls, direct } = collectFnBodyCallsAndDirectEffects(fn, typeById, fnById, pkgExportById);
    const pkgInfo = pkgExportById.get(fn.id);
    if (pkgInfo) {
      for (const e of pkgInfo.effects) direct.add(e);
    }
    edges.set(fn.id, calls);
    directEffects.set(fn.id, direct);
    const initial = new Set([...(fn.effects ?? []), ...direct]);
    transEffects.set(fn.id, initial);
    labelById.set(fn.id, pkgInfo ? pkgInfo.label : fn.name);
  }

  // Fixed-point transitive effect propagation across internal HIR + .tpkg Published Call Contracts.
  let changed = true;
  while (changed) {
    changed = false;
    for (const [id, callees] of edges.entries()) {
      const cur = transEffects.get(id);
      for (const cid of callees) {
        const ce = transEffects.get(cid);
        if (!ce) continue;
        for (const eff of ce) {
          if (!cur.has(eff)) {
            cur.add(eff);
            changed = true;
          }
        }
      }
    }
  }

  const findShortestChain = (startId, forbidEff) => {
    const queue = [{ id: startId, path: [labelById.get(startId) ?? startId] }];
    const visited = new Set([startId]);
    let fallbackLeaf = null;
    while (queue.length > 0) {
      const cur = queue.shift();
      if (effectViolatesForbidden(directEffects.get(cur.id), forbidEff)) {
        return cur.path;
      }
      const nextCallees = (edges.get(cur.id) ?? []).filter((cid) =>
        effectViolatesForbidden(transEffects.get(cid), forbidEff),
      );
      if (nextCallees.length === 0 && !fallbackLeaf) {
        fallbackLeaf = cur.path;
      }
      for (const cid of nextCallees) {
        if (visited.has(cid)) continue;
        visited.add(cid);
        queue.push({ id: cid, path: [...cur.path, labelById.get(cid) ?? cid] });
      }
    }
    return fallbackLeaf ?? [labelById.get(startId) ?? startId];
  };

  const violations = [];
  const seenKeys = new Set();
  const checkEntry = (fn, forbidEff, source) => {
    const effs = transEffects.get(fn.id);
    if (!effectViolatesForbidden(effs, forbidEff)) return;
    const key = `${fn.id}|${forbidEff}`;
    if (seenKeys.has(key)) return;
    seenKeys.add(key);
    const code = EFFECT_TO_DIAG_CODE[forbidEff];
    const callChain = findShortestChain(fn.id, forbidEff);
    violations.push({
      code,
      entry: fn.name,
      hirId: fn.id,
      forbid: forbidEff,
      source,
      callChain,
      message: `${code}: entry '${fn.name}' forbids '${forbidEff}' (call chain: ${callChain.join(' -> ')} [${forbidEff}])`,
    });
  };

  for (const pol of policies) {
    const fn = fnById.get(pol.entry) ?? fnByName.get(pol.entry);
    if (!fn) {
      violations.push({
        code: 'r12-effect-policy-entry-missing',
        entry: pol.entry,
        hirId: '',
        forbid: pol.forbid[0],
        source: 'project-policy',
        callChain: [pol.entry],
        message: `r12-effect-policy-entry-missing: effectPolicies entry '${pol.entry}' not found in compiled program`,
      });
      continue;
    }
    for (const eff of pol.forbid) checkEntry(fn, eff, 'project-policy');
  }

  for (const fn of fns) {
    for (const mk of fn.markers ?? []) {
      const forbidEff = MARKER_TO_FORBIDDEN_EFFECT[mk];
      if (forbidEff) checkEntry(fn, forbidEff, `marker:@${mk}`);
    }
  }

  return violations;
}

export function enforceProjectEffectPolicies(hirProgram, rawPolicies = [], loadedPkgRecords = []) {
  const violations = evaluateHirEffectPolicies(hirProgram, rawPolicies, loadedPkgRecords);
  if (violations.length > 0) {
    const err = Object.assign(
      new TypeError(violations.map((v) => v.message).join('; ')),
      { code: violations[0].code, violations },
    );
    throw err;
  }
  return { ok: true, violations: [] };
}
