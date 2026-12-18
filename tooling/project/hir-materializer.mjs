// SPDX-License-Identifier: MIT
// Fail-Closed `tsfg.hir.v1` -> TypeScript Materializer & Package `.d.ts` Builder.
import {
  INT_SCALAR_TYPES,
  mangleGenericName,
  parseGenericTypeApp,
  readBalanced,
  splitTopLevelBy,
  splitTopLevelCommas,
} from './manifest.mjs';
import {
  CHECKED_CONV_FN,
  REINTERPRET_CONV_FN,
  WRAP_CONV_FN,
  buildInlineConvHelperCode,
  canEmitInlineConvHelper,
  inlineConvHelperName,
} from './hir-inline-conv.mjs';

export function hirTypeToTs(ty, mangleGenericMap = null) {
  if (!ty) return 'void';
  let s = String(ty).trim();
  if (s.startsWith('$TP:')) return s.slice(4);
  if (s.startsWith('$SELF:')) return s.slice(6);

  const unionParts = splitTopLevelBy(s, '|');
  if (unionParts.length > 1) {
    return unionParts.map((p) => hirTypeToTs(p, mangleGenericMap)).join(' | ');
  }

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

  if (s.startsWith('[') && s.endsWith(']')) {
    const elems = splitTopLevelCommas(s.slice(1, -1));
    return `[${elems.map((e) => hirTypeToTs(e, mangleGenericMap)).join(', ')}]`;
  }

  if (s.startsWith('fn(')) {
    const pBal = readBalanced(s, 2, '(', ')');
    if (pBal && s.slice(pBal.end).startsWith('->')) {
      const pTypes = splitTopLevelCommas(pBal.inner);
      const retT = hirTypeToTs(s.slice(pBal.end + 2), mangleGenericMap);
      const pList = pTypes.map((pt, idx) => `_p${idx}: ${hirTypeToTs(pt, mangleGenericMap)}`).join(', ');
      return `((${pList}) => ${retT})`;
    }
  }

  if (/^(?:type|ctor|fn|method|builtin):/.test(s)) {
    const firstColon = s.indexOf(':');
    const rest = s.slice(firstColon + 1);
    const nextColon = rest.indexOf(':', rest.length >= 2 && rest[1] === ':' ? 2 : 0);
    s = nextColon >= 0 ? rest.slice(nextColon + 1) : rest;
    if (s.startsWith('$TP:')) return s.slice(4);
    if (s.startsWith('$SELF:')) return s.slice(6);
  }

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

function normalizeEmitCtx(ctxOrMap) {
  if (ctxOrMap instanceof Map) {
    return {
      fnNameById: ctxOrMap,
      fnById: new Map(),
      typeNameById: new Map(),
      mangleGenericMap: null,
      forV3: false,
      loopSeq: { n: 0 },
      usedConvHelpers: null,
      concreteClassCtorMap: null,
      thisIdent: 'this',
      superHelperNameByFnId: null,
    };
  }
  return {
    fnNameById: ctxOrMap?.fnNameById ?? new Map(),
    fnById: ctxOrMap?.fnById ?? new Map(),
    typeNameById: ctxOrMap?.typeNameById ?? new Map(),
    mangleGenericMap: ctxOrMap?.mangleGenericMap ?? null,
    forV3: Boolean(ctxOrMap?.forV3),
    loopSeq: ctxOrMap?.loopSeq ?? { n: 0 },
    usedConvHelpers: ctxOrMap?.usedConvHelpers ?? null,
    concreteClassCtorMap: ctxOrMap?.concreteClassCtorMap ?? null,
    thisIdent: ctxOrMap?.thisIdent ?? 'this',
    superHelperNameByFnId: ctxOrMap?.superHelperNameByFnId ?? null,
  };
}

export function synthConcreteDefaultExpr(tyName, concreteClassCtorMap, visited = new Set()) {
  const t = String(tyName ?? '').trim();
  if (INT_SCALAR_TYPES.has(t) || t === 'f16' || t === 'f32' || t === 'f64' || t === 'number') return '0';
  if (t === 'bool' || t === 'boolean') return 'false';
  if (t === 'string') return '""';
  if (t === 'null') return 'null';
  if (t === 'undefined' || t === 'void') return 'undefined';
  if (concreteClassCtorMap && concreteClassCtorMap.has(t) && !visited.has(t)) {
    const nextVisited = new Set(visited);
    nextVisited.add(t);
    const paramTypes = concreteClassCtorMap.get(t);
    const argExprs = [];
    for (const pt of paramTypes) {
      const expr = synthConcreteDefaultExpr(pt, concreteClassCtorMap, nextVisited);
      if (expr === null) return null;
      argExprs.push(expr);
    }
    return `new ${t}(${argExprs.join(', ')})`;
  }
  return null;
}

/**
 * @param {any} expr
 * @param {any} [ctxOrMap]
 */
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
      return ctx.thisIdent;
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
      const rawArgs = expr.args ?? [];
      const callArgs = rawArgs.length > 0 && rawArgs[0]?.kind === 'this' ? rawArgs.slice(1) : rawArgs;
      return `super(${callArgs.map(emit).join(', ')})`;
    }
    case 'super_method': {
      const targetFn = ctx.fnById.get(expr.target);
      const rawArgs = expr.args ?? [];
      const callArgs = rawArgs.length > 0 && rawArgs[0]?.kind === 'this' ? rawArgs.slice(1) : rawArgs;
      if (ctx.forV3 && ctx.superHelperNameByFnId?.has(expr.target)) {
        const helperName = ctx.superHelperNameByFnId.get(expr.target);
        const allArgs = [ctx.thisIdent, ...callArgs.map(emit)].join(', ');
        return `${helperName}(${allArgs})`;
      }
      if (targetFn?.kind === 'getter') return `super.${expr.name}`;
      if (targetFn?.kind === 'setter') return `(super.${expr.name} = ${emit(callArgs[0])})`;
      return `super.${expr.name}(${callArgs.map(emit).join(', ')})`;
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
      const operandNode = expr.left ?? expr.args?.[0];
      const arg = emit(operandNode);
      const target = tyStr(expr.type);
      const srcTy = operandNode?.type ? tyStr(operandNode.type) : '';
      const convKind = expr.convKind || 'checked';
      if (srcTy && srcTy === target && convKind !== 'reinterpret') {
        return `(${arg})`;
      }
      if (ctx.usedConvHelpers && canEmitInlineConvHelper(convKind, srcTy, target)) {
        const key = `${convKind}|${srcTy}|${target}`;
        ctx.usedConvHelpers.add(key);
        return `${inlineConvHelperName(convKind, srcTy, target)}(${arg})`;
      }
      if (ctx.forV3) return `(${arg} as ${target})`;
      if (convKind === 'wrap' && WRAP_CONV_FN[target]) return `${WRAP_CONV_FN[target]}(${arg})`;
      if (convKind === 'reinterpret' && REINTERPRET_CONV_FN[target]) return `${REINTERPRET_CONV_FN[target]}(${arg})`;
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

/**
 * @param {any} stmts
 * @param {any} [ctxOrMap]
 * @param {string} [indent]
 */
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

export function emitConcreteSpecializationLines(spec, ctx) {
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
    const ft = tyStr(f.type);
    let defExpr = f.defaultVal ? ` = ${emitHirExpr(f.defaultVal, ctx)}` : '';
    if (!defExpr && ctx.concreteClassCtorMap?.has(ft)) {
      const synth = synthConcreteDefaultExpr(ft, ctx.concreteClassCtorMap, new Set([spec.mangledName]));
      if (synth !== null) defExpr = ` = ${synth}`;
    }
    lines.push(`  ${f.name}: ${ft}${defExpr};`);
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

function orderClassTypesBaseFirst(types) {
  const classTypes = (types ?? []).filter(
    (td) => td.kind !== 'interface' && td.kind !== 'struct_lit' && td.kind !== 'tuple',
  );
  const byId = new Map(classTypes.map((td) => [td.id, td]));
  const visited = new Set();
  const ordered = [];
  const visit = (td) => {
    if (!td || visited.has(td.id)) return;
    visited.add(td.id);
    if (td.baseClass && byId.has(td.baseClass)) {
      visit(byId.get(td.baseClass));
    }
    ordered.push(td);
  };
  for (const td of classTypes) visit(td);
  return ordered;
}

function collectInheritedFieldNames(td, typeById) {
  const inherited = new Set();
  const seen = new Set([td.id]);
  let curBase = td.baseClass;
  while (curBase && !seen.has(curBase)) {
    seen.add(curBase);
    const baseTd = typeById.get(curBase);
    if (!baseTd) break;
    for (const f of baseTd.fields ?? []) inherited.add(f.name);
    curBase = baseTd.baseClass;
  }
  return inherited;
}

/**
 * Reconstruct a linkable tsfg module strictly from a `.tpkg`'s archived `tsfg.hir.v1` concrete HIR
 * and `genericTemplates` (ZERO access to deleted original `.ts` source files).
 */
export function materializeDetachedPackageModule(loadedPkg, opts = {}) {
  const includeGenericTemplates = opts.includeGenericTemplates ?? true;
  const concreteSpecializations = opts.concreteSpecializations ?? [];
  const forV3 = Boolean(opts.forV3);
  const mangleGenericMap = opts.mangleGenericMap ?? null;

  const headerLine = `// Materialized from precompiled .tpkg '${loadedPkg.name}@${loadedPkg.version}' (digest: ${loadedPkg.digest})`;
  const bodyLines = [];
  const fnNameById = new Map();
  const fnById = new Map();
  const typeNameById = new Map();
  const typeById = new Map();
  const prog = loadedPkg.hirProgram;

  if (prog) {
    for (const fn of prog.functions ?? []) {
      fnNameById.set(fn.id, fn.name);
      fnById.set(fn.id, fn);
    }
    for (const td of prog.types ?? []) {
      typeNameById.set(td.id, td.name);
      typeById.set(td.id, td);
    }
  }
  const tyStr = (t) => hirTypeToTs(t, mangleGenericMap);
  const concreteClassCtorMap = includeGenericTemplates ? null : new Map();
  if (concreteClassCtorMap) {
    if (prog) {
      for (const td of orderClassTypesBaseFirst(prog.types)) {
        const ctor = td.constructorId ? fnById.get(td.constructorId) : null;
        const paramTypes = (ctor?.params ?? []).filter((p) => p.name !== 'this').map((p) => tyStr(p.type));
        concreteClassCtorMap.set(td.name, paramTypes);
      }
    }
    for (const spec of concreteSpecializations) {
      if (spec.kind !== 'class') continue;
      const paramTypes = (spec.hirConstructor?.params ?? []).filter((p) => p.name !== 'this').map((p) => tyStr(p.type));
      concreteClassCtorMap.set(spec.mangledName, paramTypes);
    }
  }
  const usedConvHelpers = new Set();
  const superHelperNameByFnId = forV3 && prog ? new Map() : null;
  const superHelperMethodList = [];
  if (superHelperNameByFnId && prog) {
    const neededSuperFnIds = new Set();
    const walkForSuperMethods = (node) => {
      if (!node || typeof node !== 'object') return;
      if (Array.isArray(node)) {
        for (const item of node) walkForSuperMethods(item);
        return;
      }
      if (node.kind === 'super_method' && node.target) {
        neededSuperFnIds.add(node.target);
      }
      for (const v of Object.values(node)) walkForSuperMethods(v);
    };
    walkForSuperMethods(prog.functions);
    for (const td of orderClassTypesBaseFirst(prog.types)) {
      if (!td.baseClass) continue;
      for (const ms of td.methods ?? []) {
        const mfn = fnById.get(ms.functionId);
        if (mfn && mfn.ownerClass && mfn.ownerClass !== td.id) {
          neededSuperFnIds.add(mfn.id);
        }
      }
    }
    for (const td of orderClassTypesBaseFirst(prog.types)) {
      for (const ms of td.methods ?? []) {
        const mfn = fnById.get(ms.functionId);
        if (!mfn || mfn.ownerClass !== td.id) continue;
        if (!neededSuperFnIds.has(mfn.id)) continue;
        const helperName = `__tsfg_super_${td.name}_${ms.name}`;
        superHelperNameByFnId.set(mfn.id, helperName);
        superHelperMethodList.push({ td, ms, mfn, helperName });
      }
    }
  }
  const ctx = {
    fnNameById,
    fnById,
    typeNameById,
    mangleGenericMap,
    forV3,
    loopSeq: { n: 0 },
    usedConvHelpers,
    concreteClassCtorMap,
    thisIdent: 'this',
    superHelperNameByFnId,
  };

  if (prog) {
    const ctorAndMethodIds = new Set();
    if (!forV3) {
      for (const td of prog.types ?? []) {
        if (td.kind !== 'interface') continue;
        bodyLines.push(`export interface ${td.name} {`);
        for (const f of td.fields ?? []) {
          const ro = f.readonly ? 'readonly ' : '';
          const opt = f.optional ? '?' : '';
          bodyLines.push(`  ${ro}${f.name}${opt}: ${tyStr(f.type)};`);
        }
        for (const ms of td.methods ?? []) {
          const ps = (ms.paramTypes ?? []).map((pt, idx) => `_p${idx}: ${tyStr(pt)}`).join(', ');
          const opt = ms.optional ? '?' : '';
          bodyLines.push(`  ${ms.name}${opt}(${ps}): ${tyStr(ms.returnType)};`);
        }
        bodyLines.push('}');
      }
    }
    for (const td of orderClassTypesBaseFirst(prog.types)) {
      if (td.kind === 'component') bodyLines.push('@component');
      else if (td.kind === 'value') bodyLines.push('@value');
      const ext = td.baseClass ? ` extends ${typeNameById.get(td.baseClass) ?? tyStr(td.baseClass)}` : '';
      const impls = (td.implements ?? []).length > 0
        ? ` implements ${td.implements.map((id) => typeNameById.get(id) ?? tyStr(id)).join(', ')}`
        : '';
      bodyLines.push(`export class ${td.name}${ext}${impls} {`);
      const inheritedFields = td.baseClass ? collectInheritedFieldNames(td, typeById) : new Set();
      for (const f of td.fields ?? []) {
        if (inheritedFields.has(f.name)) continue;
        const ro = f.readonly ? 'readonly ' : '';
        const ft = tyStr(f.type);
        let defExpr = f.defaultVal ? ` = ${emitHirExpr(f.defaultVal, ctx)}` : '';
        if (!defExpr && concreteClassCtorMap?.has(ft)) {
          const synth = synthConcreteDefaultExpr(ft, concreteClassCtorMap, new Set([td.name]));
          if (synth !== null) defExpr = ` = ${synth}`;
        }
        bodyLines.push(`  ${ro}${f.name}: ${ft}${defExpr};`);
      }
      if (td.constructorId) {
        ctorAndMethodIds.add(td.constructorId);
        const ctor = fnById.get(td.constructorId);
        if (ctor) {
          const ps = (ctor.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
          const bodyStmts = (ctor.body ?? []).filter((st) => !(st.kind === 'return' && st.expr?.kind === 'this'));
          bodyLines.push(`  constructor(${ps}) {`);
          bodyLines.push(...emitHirStmts(bodyStmts, ctx, '    '));
          bodyLines.push('  }');
        }
      }
      for (const ms of td.methods ?? []) {
        ctorAndMethodIds.add(ms.functionId);
        const mfn = fnById.get(ms.functionId);
        if (!mfn) continue;
        const isInheritedFromAncestor = Boolean(td.baseClass && mfn.ownerClass && mfn.ownerClass !== td.id);
        if (!forV3 && isInheritedFromAncestor) continue;
        const nonThisParams = (mfn.params ?? []).filter((p) => p.name !== 'this');
        const ps = nonThisParams.map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
        const isOverride = ms.kind !== 'static_method' && (Boolean(ms.override) || isInheritedFromAncestor);
        const ovPrefix = isOverride ? 'override ' : '';
        const prefix = ms.kind === 'getter' ? 'get ' : ms.kind === 'setter' ? 'set ' : ms.kind === 'static_method' ? 'static ' : '';
        const retType = tyStr(mfn.returnType);
        const retSig = ms.kind === 'setter' ? '' : `: ${retType}`;
        bodyLines.push(`  ${ovPrefix}${prefix}${ms.name}(${ps})${retSig} {`);
        if (forV3 && superHelperNameByFnId?.has(mfn.id)) {
          const helperName = superHelperNameByFnId.get(mfn.id);
          const argList = ['this', ...nonThisParams.map((p) => p.name)].join(', ');
          const callLine = retType === 'void' || ms.kind === 'setter'
            ? `    ${helperName}(${argList});`
            : `    return ${helperName}(${argList});`;
          bodyLines.push(callLine);
        } else {
          bodyLines.push(...emitHirStmts(mfn.body, ctx, '    '));
        }
        bodyLines.push('  }');
      }
      bodyLines.push('}');
    }
    for (const entry of superHelperMethodList) {
      const { td, mfn, helperName } = entry;
      const nonThisParams = (mfn.params ?? []).filter((p) => p.name !== 'this');
      const allParams = [`__tsfg_self: ${td.name}`, ...nonThisParams.map((p) => `${p.name}: ${tyStr(p.type)}`)].join(', ');
      const retType = tyStr(mfn.returnType);
      const helperCtx = { ...ctx, thisIdent: '__tsfg_self' };
      bodyLines.push(`function ${helperName}(${allParams}): ${retType} {`);
      bodyLines.push(...emitHirStmts(mfn.body, helperCtx, '  '));
      bodyLines.push('}');
    }
    for (const g of prog.globals ?? []) {
      const kw = g.mutable ? 'let' : 'const';
      const exp = g.exported ? 'export ' : '';
      const init = g.initExpr ? ` = ${emitHirExpr(g.initExpr, ctx)}` : '';
      bodyLines.push(`${exp}${kw} ${g.name}: ${tyStr(g.type)}${init};`);
    }
    for (const fn of prog.functions ?? []) {
      if (ctorAndMethodIds.has(fn.id)) continue;
      if (fn.kind !== 'function' && fn.kind !== 'ecs_system' && fn.kind !== 'gpu_kernel') continue;
      if (forV3 && (fn.kind === 'ecs_system' || fn.kind === 'gpu_kernel')) continue;
      if (fn.kind === 'ecs_system') bodyLines.push('@system');
      else if (fn.kind === 'gpu_kernel') bodyLines.push('@gpu_kernel');
      for (const mk of fn.markers ?? []) {
        if (mk === 'no_alloc' || mk === 'no_gc' || mk === 'no_host_io' || mk === 'must_use') {
          bodyLines.push(`@${mk}`);
        }
      }
      const exp = fn.exported ? 'export ' : '';
      const ps = (fn.params ?? []).map((p) => `${p.name}: ${tyStr(p.type)}`).join(', ');
      bodyLines.push(`${exp}function ${fn.name}(${ps}): ${tyStr(fn.returnType)} {`);
      bodyLines.push(...emitHirStmts(fn.body, ctx, '  '));
      bodyLines.push('}');
    }
  }

  for (const spec of concreteSpecializations) {
    bodyLines.push(...emitConcreteSpecializationLines(spec, ctx));
  }

  if (includeGenericTemplates) {
    for (const tmpl of loadedPkg.genericTemplates ?? []) {
      const tpSig = tmpl.typeParams.map((tp) => (tp.constraint ? `${tp.name} extends ${tp.constraint}` : tp.name)).join(', ');
      if (tmpl.kind === 'function') {
        const fn = tmpl.hirTemplate;
        const ps = (fn.params ?? []).map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
        bodyLines.push(`export function ${tmpl.name}<${tpSig}>(${ps}): ${hirTypeToTs(fn.returnType)} {`);
        bodyLines.push(...emitHirStmts(fn.body, ctx, '  '));
        bodyLines.push('}');
      } else if (tmpl.kind === 'class') {
        const td = tmpl.hirTemplate.typeDecl;
        const heritageStr = tmpl.heritage ? ` ${tmpl.heritage}` : '';
        bodyLines.push(`export class ${tmpl.name}<${tpSig}>${heritageStr} {`);
        for (const f of td.fields ?? []) {
          bodyLines.push(`  ${f.name}: ${hirTypeToTs(f.type)};`);
        }
        if (tmpl.hirTemplate.constructorFn) {
          const ctor = tmpl.hirTemplate.constructorFn;
          const ps = (ctor.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
          const bodyStmts = (ctor.body ?? []).filter((st) => !(st.kind === 'return' && st.expr?.kind === 'this'));
          bodyLines.push(`  constructor(${ps}) {`);
          bodyLines.push(...emitHirStmts(bodyStmts, ctx, '    '));
          bodyLines.push('  }');
        }
        for (const mf of tmpl.hirTemplate.methodFns ?? []) {
          const shortName = mf.name.includes('#') ? mf.name.slice(mf.name.indexOf('#') + 1) : mf.name;
          const ps = (mf.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ');
          bodyLines.push(`  ${shortName}(${ps}): ${hirTypeToTs(mf.returnType)} {`);
          bodyLines.push(...emitHirStmts(mf.body, ctx, '    '));
          bodyLines.push('  }');
        }
        bodyLines.push('}');
      }
    }
  }

  const convHelperLines = [...usedConvHelpers]
    .sort()
    .map((key) => {
      const [convKind, srcTy, dstTy] = key.split('|');
      return buildInlineConvHelperCode(convKind, srcTy, dstTy);
    });

  return [headerLine, ...convHelperLines, ...bodyLines].join('\n') + '\n';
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

export function buildCombinedPackageDts(abiDts, hirProgram, genericTemplates) {
  const sections = [abiDts.trimEnd()];
  const declared = new Set();
  for (const m of abiDts.matchAll(/\bfunction\s+([A-Za-z_]\w*)/g)) declared.add(m[1]);
  for (const m of abiDts.matchAll(/\b(?:interface|class|type)\s+([A-Za-z_]\w*)/g)) declared.add(m[1]);

  if (hirProgram) {
    const fnById = new Map((hirProgram.functions ?? []).map((f) => [f.id, f]));
    const typeNameById = new Map((hirProgram.types ?? []).map((t) => [t.id, t.name]));
    const typeById = new Map((hirProgram.types ?? []).map((t) => [t.id, t]));

    for (const td of hirProgram.types ?? []) {
      if (td.kind !== 'interface' || declared.has(td.name)) continue;
      declared.add(td.name);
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
    }
    for (const td of orderClassTypesBaseFirst(hirProgram.types)) {
      if (declared.has(td.name)) continue;
      declared.add(td.name);
      const ext = td.baseClass ? ` extends ${typeNameById.get(td.baseClass) ?? hirTypeToTs(td.baseClass)}` : '';
      const impls = (td.implements ?? []).length > 0
        ? ` implements ${td.implements.map((id) => typeNameById.get(id) ?? hirTypeToTs(id)).join(', ')}`
        : '';
      const cLines = [`export declare class ${td.name}${ext}${impls} {`];
      const inheritedFields = td.baseClass ? collectInheritedFieldNames(td, typeById) : new Set();
      for (const f of td.fields ?? []) {
        if (inheritedFields.has(f.name)) continue;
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
        if (td.baseClass && mfn?.ownerClass && mfn.ownerClass !== td.id) continue;
        const ps = mfn
          ? (mfn.params ?? []).filter((p) => p.name !== 'this').map((p) => `${p.name}: ${hirTypeToTs(p.type)}`).join(', ')
          : (ms.paramTypes ?? []).map((pt, idx) => `_p${idx}: ${hirTypeToTs(pt)}`).join(', ');
        const ret = hirTypeToTs(mfn?.returnType ?? ms.returnType);
        cLines.push(`  ${ms.name}(${ps}): ${ret};`);
      }
      cLines.push('}');
      sections.push(cLines.join('\n'));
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
