// SPDX-License-Identifier: MIT
// Inline Scalar Conversion Helper Emission for Detached HIR Materialization.

export const CHECKED_CONV_FN = Object.freeze({
  i8: 'toI8', u8: 'toU8', i16: 'toI16', u16: 'toU16',
  i32: 'toI32', u32: 'toU32', i64: 'toI64', u64: 'toU64',
  isize: 'toIsize', usize: 'toUsize', f16: 'toF16', f32: 'toF32', f64: 'toF64',
});

export const WRAP_CONV_FN = Object.freeze({
  i8: 'wrapI8', u8: 'wrapU8', i16: 'wrapI16', u16: 'wrapU16',
  i32: 'wrapI32', u32: 'wrapU32', i64: 'wrapI64', u64: 'wrapU64',
  isize: 'wrapIsize', usize: 'wrapUsize',
});

export const REINTERPRET_CONV_FN = Object.freeze({
  u16: 'f16ToU16Bits', f16: 'u16BitsToF16',
  u32: 'f32ToU32Bits', f32: 'u32BitsToF32',
  u64: 'f64ToU64Bits', f64: 'u64BitsToF64',
});

const SCALAR_INLINE_SPEC = Object.freeze({
  i8:  { signed: true,  isFloat: false, bits: 8,  min: -128,        max: 127,        minStr: '-128',                 maxStr: '127',                  topBitStr: '64',                  modStr: '256',                  halfModStr: '128' },
  i16: { signed: true,  isFloat: false, bits: 16, min: -32768,      max: 32767,      minStr: '-32768',               maxStr: '32767',                topBitStr: '16384',               modStr: '65536',                halfModStr: '32768' },
  i32: { signed: true,  isFloat: false, bits: 32, min: -2147483648, max: 2147483647, minStr: '-2147483648',          maxStr: '2147483647',           topBitStr: '1073741824',          modStr: '4294967296',           halfModStr: '2147483648' },
  i64: { signed: true,  isFloat: false, bits: 64, min: -9223372036854775808, max: 9223372036854775807, minStr: '-9223372036854775808', maxStr: '9223372036854775807', topBitStr: '4611686018427387904', modStr: '18446744073709551616', halfModStr: '9223372036854775808' },
  u8:  { signed: false, isFloat: false, bits: 8,  min: 0,           max: 255,        minStr: '0',                    maxStr: '255',                  topBitStr: '128',                 modStr: '256',                  halfModStr: '128' },
  u16: { signed: false, isFloat: false, bits: 16, min: 0,           max: 65535,      minStr: '0',                    maxStr: '65535',                topBitStr: '32768',               modStr: '65536',                halfModStr: '32768' },
  u32: { signed: false, isFloat: false, bits: 32, min: 0,           max: 4294967295, minStr: '0',                    maxStr: '4294967295',           topBitStr: '2147483648',          modStr: '4294967296',           halfModStr: '2147483648' },
  u64: { signed: false, isFloat: false, bits: 64, min: 0,           max: 18446744073709551615, minStr: '0',          maxStr: '18446744073709551615', topBitStr: '9223372036854775808', modStr: '18446744073709551616', halfModStr: '9223372036854775808' },
  f32: { signed: true,  isFloat: true,  bits: 32, min: null,        max: null,       minStr: null,                   maxStr: null,                   topBitStr: '2147483648',          modStr: null,                   halfModStr: null },
  f64: { signed: true,  isFloat: true,  bits: 64, min: null,        max: null,       minStr: null,                   maxStr: null,                   topBitStr: '9223372036854775808', modStr: null,                   halfModStr: null },
});

const REINTERPRET_INLINE_PAIRS = new Set([
  'f32|u32', 'u32|f32', 'f32|i32', 'i32|f32',
  'f64|u64', 'u64|f64', 'f64|i64', 'i64|f64',
]);

export function normalizeInlineScalarTy(ty) {
  if (ty === 'isize') return 'i64';
  if (ty === 'usize') return 'u64';
  return ty;
}

export function canEmitInlineConvHelper(convKind, srcTy, dstTy) {
  const s = normalizeInlineScalarTy(srcTy);
  const d = normalizeInlineScalarTy(dstTy);
  if (convKind === 'reinterpret') return REINTERPRET_INLINE_PAIRS.has(`${s}|${d}`);
  return Boolean(SCALAR_INLINE_SPEC[s] && SCALAR_INLINE_SPEC[d] && s !== d);
}

export function inlineConvHelperName(convKind, srcTy, dstTy) {
  const s = normalizeInlineScalarTy(srcTy);
  const d = normalizeInlineScalarTy(dstTy);
  const mode = convKind === 'wrap' ? 'wrap' : convKind === 'reinterpret' ? 'reinterpret' : 'checked';
  return `__tsfg_conv_${mode}_${s}_to_${d}`;
}

function pickMinTopBitStr(src, dst) {
  const s = BigInt(src.topBitStr);
  const d = BigInt(dst.topBitStr);
  return (s < d ? s : d).toString();
}

/**
 * Emit a pure, self-contained tsfg numeric conversion helper that compiles cleanly under
 * `--tsfg-hir-v1` and `compileTsFilesToCoreAndR05` with exact checked/wrap/reinterpret semantics.
 */
export function buildInlineConvHelperCode(convKind, rawSrcTy, rawDstTy) {
  const srcTy = normalizeInlineScalarTy(rawSrcTy);
  const dstTy = normalizeInlineScalarTy(rawDstTy);
  const fnName = inlineConvHelperName(convKind, srcTy, dstTy);
  const src = SCALAR_INLINE_SPEC[srcTy];
  const dst = SCALAR_INLINE_SPEC[dstTy];
  const mode = convKind === 'wrap' ? 'wrap' : convKind === 'reinterpret' ? 'reinterpret' : 'checked';

  if (mode === 'reinterpret') {
    if (srcTy === 'f32' && dstTy === 'u32') {
      return [
        `function ${fnName}_mant(m0: f32): u32 {`,
        '  const two: f32 = 2;',
        '  let m: f32 = m0;',
        '  let mant: u32 = 0;',
        '  let bitF: f32 = 4194304;',
        '  let bitU: u32 = 4194304;',
        '  while (bitU >= 1) {',
        '    if (m >= bitF) { m = m - bitF; mant = mant + bitU; }',
        '    bitF = bitF / two;',
        '    bitU = bitU / 2;',
        '  }',
        '  return mant;',
        '}',
        `function ${fnName}(x: f32): u32 {`,
        '  const z: f32 = 0; const one: f32 = 1; const two: f32 = 2; const scale: f32 = 8388608; const inf: f32 = one / z;',
        '  if (x !== x) { return 2143289344; }',
        '  let sign: u32 = 0; let a: f32 = x;',
        '  if (a < z) { sign = 2147483648; a = -a; }',
        '  if (a === z) { if (one / x < z) { return 2147483648; } return 0; }',
        '  if (a === inf) { return sign + 2139095040; }',
        '  let exp: u32 = 127; let m: f32 = a;',
        '  while (m >= two) { m = m / two; exp = exp + 1; }',
        '  while (m < one && exp > 1) { m = m * two; exp = exp - 1; }',
        `  if (m < one) { return sign + ${fnName}_mant(m * scale); }`,
        `  return sign + exp * 8388608 + ${fnName}_mant((m - one) * scale);`,
        '}',
      ].join('\n');
    }
    if (srcTy === 'u32' && dstTy === 'f32') {
      return [
        `function ${fnName}_mant(rem0: u32): f32 {`,
        '  const two: f32 = 2;',
        '  let rem: u32 = rem0;',
        '  let mant: f32 = 0;',
        '  let mBitU: u32 = 4194304;',
        '  let mBitF: f32 = 4194304;',
        '  while (mBitU >= 1) {',
        '    if (rem >= mBitU) { rem = rem - mBitU; mant = mant + mBitF; }',
        '    mBitU = mBitU / 2;',
        '    mBitF = mBitF / two;',
        '  }',
        '  return mant;',
        '}',
        `function ${fnName}(bits: u32): f32 {`,
        '  const z: f32 = 0; const one: f32 = 1; const two: f32 = 2; const scale: f32 = 8388608; const inf: f32 = one / z;',
        '  let rem: u32 = bits; let neg: bool = false;',
        '  if (rem >= 2147483648) { neg = true; rem = rem - 2147483648; }',
        '  const exp: u32 = rem / 8388608;',
        `  const mant: f32 = ${fnName}_mant(rem % 8388608);`,
        '  if (exp === 255) { if (mant !== z) { return z / z; } if (neg) { return -inf; } return inf; }',
        '  let res: f32 = one + mant / scale; let e: u32 = exp;',
        '  if (exp === 0) { res = mant / scale; e = 1; }',
        '  while (e > 127) { res = res * two; e = e - 1; }',
        '  while (e < 127) { res = res / two; e = e + 1; }',
        '  if (neg) { return -res; }',
        '  return res;',
        '}',
      ].join('\n');
    }
    if (srcTy === 'f32' && dstTy === 'i32') {
      const f2u = buildInlineConvHelperCode('reinterpret', 'f32', 'u32').replaceAll('__tsfg_conv_reinterpret_f32_to_u32', `${fnName}_u`);
      const u2i = buildInlineConvHelperCode('wrap', 'u32', 'i32').replaceAll('__tsfg_conv_wrap_u32_to_i32', `${fnName}_i`);
      return `${f2u}\n${u2i}\nfunction ${fnName}(x: f32): i32 { return ${fnName}_i(${fnName}_u(x)); }`;
    }
    if (srcTy === 'i32' && dstTy === 'f32') {
      const i2u = buildInlineConvHelperCode('wrap', 'i32', 'u32').replaceAll('__tsfg_conv_wrap_i32_to_u32', `${fnName}_u`);
      const u2f = buildInlineConvHelperCode('reinterpret', 'u32', 'f32').replaceAll('__tsfg_conv_reinterpret_u32_to_f32', `${fnName}_f`);
      return `${i2u}\n${u2f}\nfunction ${fnName}(x: i32): f32 { return ${fnName}_f(${fnName}_u(x)); }`;
    }
    if (srcTy === 'f64' && dstTy === 'u64') {
      return [
        `function ${fnName}_mant(m0: f64): u64 {`,
        '  const two: f64 = 2;',
        '  let m: f64 = m0;',
        '  let mant: u64 = 0;',
        '  let bitF: f64 = 2251799813685248;',
        '  let bitU: u64 = 2251799813685248;',
        '  while (bitU >= 1) {',
        '    if (m >= bitF) { m = m - bitF; mant = mant + bitU; }',
        '    bitF = bitF / two;',
        '    bitU = bitU / 2;',
        '  }',
        '  return mant;',
        '}',
        `function ${fnName}(x: f64): u64 {`,
        '  const z: f64 = 0; const one: f64 = 1; const two: f64 = 2; const scale: f64 = 4503599627370496; const inf: f64 = one / z;',
        '  if (x !== x) { return 9221120237041090560; }',
        '  let sign: u64 = 0; let a: f64 = x;',
        '  if (a < z) { sign = 9223372036854775808; a = -a; }',
        '  if (a === z) { if (one / x < z) { return 9223372036854775808; } return 0; }',
        '  if (a === inf) { return sign + 9218868437227405312; }',
        '  let exp: u64 = 1023; let m: f64 = a;',
        '  while (m >= two) { m = m / two; exp = exp + 1; }',
        '  while (m < one && exp > 1) { m = m * two; exp = exp - 1; }',
        `  if (m < one) { return sign + ${fnName}_mant(m * scale); }`,
        `  return sign + exp * 4503599627370496 + ${fnName}_mant((m - one) * scale);`,
        '}',
      ].join('\n');
    }
    if (srcTy === 'u64' && dstTy === 'f64') {
      return [
        `function ${fnName}_mant(rem0: u64): f64 {`,
        '  const two: f64 = 2;',
        '  let rem: u64 = rem0;',
        '  let mant: f64 = 0;',
        '  let mBitU: u64 = 2251799813685248;',
        '  let mBitF: f64 = 2251799813685248;',
        '  while (mBitU >= 1) {',
        '    if (rem >= mBitU) { rem = rem - mBitU; mant = mant + mBitF; }',
        '    mBitU = mBitU / 2;',
        '    mBitF = mBitF / two;',
        '  }',
        '  return mant;',
        '}',
        `function ${fnName}(bits: u64): f64 {`,
        '  const z: f64 = 0; const one: f64 = 1; const two: f64 = 2; const scale: f64 = 4503599627370496; const inf: f64 = one / z;',
        '  let rem: u64 = bits; let neg: bool = false;',
        '  if (rem >= 9223372036854775808) { neg = true; rem = rem - 9223372036854775808; }',
        '  const exp: u64 = rem / 4503599627370496;',
        `  const mant: f64 = ${fnName}_mant(rem % 4503599627370496);`,
        '  if (exp === 2047) { if (mant !== z) { return z / z; } if (neg) { return -inf; } return inf; }',
        '  let res: f64 = one + mant / scale; let e: u64 = exp;',
        '  if (exp === 0) { res = mant / scale; e = 1; }',
        '  while (e > 1023) { res = res * two; e = e - 1; }',
        '  while (e < 1023) { res = res / two; e = e + 1; }',
        '  if (neg) { return -res; }',
        '  return res;',
        '}',
      ].join('\n');
    }
    if (srcTy === 'f64' && dstTy === 'i64') {
      const f2u = buildInlineConvHelperCode('reinterpret', 'f64', 'u64').replaceAll('__tsfg_conv_reinterpret_f64_to_u64', `${fnName}_u`);
      const u2i = buildInlineConvHelperCode('wrap', 'u64', 'i64').replaceAll('__tsfg_conv_wrap_u64_to_i64', `${fnName}_i`);
      return `${f2u}\n${u2i}\nfunction ${fnName}(x: f64): i64 { return ${fnName}_i(${fnName}_u(x)); }`;
    }
    if (srcTy === 'i64' && dstTy === 'f64') {
      const i2u = buildInlineConvHelperCode('wrap', 'i64', 'u64').replaceAll('__tsfg_conv_wrap_i64_to_u64', `${fnName}_u`);
      const u2f = buildInlineConvHelperCode('reinterpret', 'u64', 'f64').replaceAll('__tsfg_conv_reinterpret_u64_to_f64', `${fnName}_f`);
      return `${i2u}\n${u2f}\nfunction ${fnName}(x: i64): f64 { return ${fnName}_f(${fnName}_u(x)); }`;
    }
  }

  if (src.isFloat && dst.isFloat) {
    const mantSteps = dstTy === 'f32' ? 25 : 54;
    const overflowCheck = mode === 'checked' && srcTy === 'f64' && dstTy === 'f32'
      ? '  if (x > 3.4028234663852886e+38 || x < -3.4028234663852886e+38) { throw 1; }'
      : '';
    return [
      `function ${fnName}_mag(rem0: ${srcTy}): ${dstTy} {`,
      `  const oneS: ${srcTy} = 1; const twoS: ${srcTy} = 2;`,
      `  const zD: ${dstTy} = 0; const oneD: ${dstTy} = 1; const twoD: ${dstTy} = 2;`,
      `  let rem: ${srcTy} = rem0;`,
      `  let bitS: ${srcTy} = oneS;`,
      `  let bitD: ${dstTy} = oneD;`,
      '  while (bitS <= rem / twoS) { bitS = bitS * twoS; bitD = bitD * twoD; }',
      '  while (bitS > rem) { bitS = bitS / twoS; bitD = bitD / twoD; }',
      `  let res: ${dstTy} = zD;`,
      '  let steps: i32 = 0;',
      `  while (steps < ${mantSteps}) {`,
      '    if (rem >= bitS) { rem = rem - bitS; res = res + bitD; }',
      '    bitS = bitS / twoS;',
      '    bitD = bitD / twoD;',
      '    steps = steps + 1;',
      '  }',
      '  return res;',
      '}',
      `function ${fnName}(x: ${srcTy}): ${dstTy} {`,
      `  const zS: ${srcTy} = 0; const oneS: ${srcTy} = 1; const infS: ${srcTy} = oneS / zS;`,
      `  const zD: ${dstTy} = 0; const oneD: ${dstTy} = 1; const infD: ${dstTy} = oneD / zD;`,
      '  if (x !== x) { return zD / zD; }',
      '  if (x === infS) { return infD; }',
      '  if (x === -infS) { return -infD; }',
      ...(overflowCheck ? [overflowCheck] : []),
      '  if (x === zS) { return zD; }',
      `  if (x < zS) { return -${fnName}_mag(-x); }`,
      `  return ${fnName}_mag(x);`,
      '}',
    ].join('\n');
  }

  if (mode === 'wrap' && !src.isFloat && !dst.isFloat) {
    if (src.signed && !dst.signed && src.bits === dst.bits) {
      const halfAddExpr = src.bits === 64
        ? '(rem + 4611686018427387904) + 4611686018427387904'
        : `(rem + ${src.maxStr}) + 1`;
      return [
        `function ${fnName}(x: ${srcTy}): ${dstTy} {`,
        `  let rem: ${srcTy} = x;`,
        '  let addHi: bool = false;',
        `  if (rem < 0) { rem = ${halfAddExpr}; addHi = true; }`,
        `  let res: ${dstTy} = 0;`,
        `  let bitS: ${srcTy} = ${src.topBitStr};`,
        `  let bitD: ${dstTy} = ${src.topBitStr};`,
        '  while (bitS >= 1) {',
        '    if (rem >= bitS) { rem = rem - bitS; res = res + bitD; }',
        '    bitS = bitS / 2;',
        '    bitD = bitD / 2;',
        '  }',
        `  const halfHi: ${dstTy} = ${dst.halfModStr};`,
        '  if (addHi) { res = res + halfHi; }',
        '  return res;',
        '}',
      ].join('\n');
    }
    if (!src.signed && dst.signed && src.bits === dst.bits) {
      const halfSubExpr = dst.bits === 64
        ? '(res - 4611686018427387904) - 4611686018427387904'
        : `(res - ${dst.maxStr}) - 1`;
      return [
        `function ${fnName}(x: ${srcTy}): ${dstTy} {`,
        `  let rem: ${srcTy} = x;`,
        '  let subHi: bool = false;',
        `  if (rem >= ${dst.halfModStr}) { rem = rem - ${dst.halfModStr}; subHi = true; }`,
        `  let res: ${dstTy} = 0;`,
        `  let bitS: ${srcTy} = ${dst.topBitStr};`,
        `  let bitD: ${dstTy} = ${dst.topBitStr};`,
        '  while (bitD >= 1) {',
        '    if (rem >= bitS) { rem = rem - bitS; res = res + bitD; }',
        '    bitS = bitS / 2;',
        '    bitD = bitD / 2;',
        '  }',
        `  if (subHi) { return ${halfSubExpr}; }`,
        '  return res;',
        '}',
      ].join('\n');
    }
    const topTransfer = pickMinTopBitStr(src, dst);
    const lines = [
      `function ${fnName}(x: ${srcTy}): ${dstTy} {`,
      `  let rem: ${srcTy} = x;`,
    ];
    if (dst.bits < src.bits) {
      lines.push(`  rem = rem % ${dst.modStr};`);
      if (src.signed) {
        lines.push(`  if (rem < 0) { rem = rem + ${dst.modStr}; }`);
      }
      if (dst.signed) {
        lines.push('  let neg: bool = false;');
        lines.push(`  const modS: ${srcTy} = ${dst.modStr};`);
        lines.push(`  if (rem === ${dst.halfModStr}) { return ${dst.minStr}; }`);
        lines.push(`  if (rem > ${dst.halfModStr}) { rem = modS - rem; neg = true; }`);
        lines.push(`  let res: ${dstTy} = 0;`);
        lines.push(`  let bitS: ${srcTy} = ${topTransfer};`);
        lines.push(`  let bitD: ${dstTy} = ${topTransfer};`);
        lines.push('  while (bitD >= 1) {');
        lines.push('    if (rem >= bitS) { rem = rem - bitS; res = res + bitD; }');
        lines.push('    bitS = bitS / 2;');
        lines.push('    bitD = bitD / 2;');
        lines.push('  }');
        lines.push('  if (neg) { return -res; }');
        lines.push('  return res;');
        lines.push('}');
        return lines.join('\n');
      }
      lines.push(`  let res: ${dstTy} = 0;`);
      lines.push(`  let bitS: ${srcTy} = ${topTransfer};`);
      lines.push(`  let bitD: ${dstTy} = ${topTransfer};`);
      lines.push('  while (bitD >= 1) {');
      lines.push('    if (rem >= bitS) { rem = rem - bitS; res = res + bitD; }');
      lines.push('    bitS = bitS / 2;');
      lines.push('    bitD = bitD / 2;');
      lines.push('  }');
      lines.push('  return res;');
      lines.push('}');
      return lines.join('\n');
    }
    if (src.signed) {
      lines.push('  let neg: bool = false;');
      if (dst.signed) {
        lines.push(`  if (rem === ${src.minStr}) { return ${src.minStr}; }`);
      } else {
        lines.push(`  const halfD: ${dstTy} = ${dst.halfModStr};`);
      }
      lines.push('  if (rem < 0) {');
      lines.push('    neg = true;');
      lines.push(`    if (rem === ${src.minStr}) {`);
      const minAbsStr = String(BigInt(src.minStr) * -1n);
      if (dst.signed) {
        lines.push(`      return ${src.minStr};`);
      } else {
        lines.push(`      const minAbsD: ${dstTy} = ${minAbsStr};`);
        lines.push('      return (halfD - minAbsD) + halfD;');
      }
      lines.push('    }');
      lines.push('    rem = -rem;');
      lines.push('  }');
      lines.push(`  let res: ${dstTy} = 0;`);
      lines.push(`  let bitS: ${srcTy} = ${topTransfer};`);
      lines.push(`  let bitD: ${dstTy} = ${topTransfer};`);
      lines.push('  while (bitS >= 1) {');
      lines.push('    if (rem >= bitS) { rem = rem - bitS; res = res + bitD; }');
      lines.push('    bitS = bitS / 2;');
      lines.push('    bitD = bitD / 2;');
      lines.push('  }');
      if (dst.signed) {
        lines.push('  if (neg) { return -res; }');
      } else {
        lines.push('  if (neg && res > 0) { return (halfD - res) + halfD; }');
      }
      lines.push('  return res;');
      lines.push('}');
      return lines.join('\n');
    }
    lines.push(`  let res: ${dstTy} = 0;`);
    lines.push(`  let bitS: ${srcTy} = ${topTransfer};`);
    lines.push(`  let bitD: ${dstTy} = ${topTransfer};`);
    lines.push('  while (bitS >= 1) {');
    lines.push('    if (rem >= bitS) { rem = rem - bitS; res = res + bitD; }');
    lines.push('    bitS = bitS / 2;');
    lines.push('    bitD = bitD / 2;');
    lines.push('  }');
    lines.push('  return res;');
    lines.push('}');
    return lines.join('\n');
  }

  const lines = [`function ${fnName}(x: ${srcTy}): ${dstTy} {`];
  if (src.isFloat) lines.push(`  const zS: ${srcTy} = 0; const twoS: ${srcTy} = 2;`);
  if (dst.isFloat) lines.push(`  const twoD: ${dstTy} = 2;`);

  if (!dst.isFloat && mode === 'checked') {
    const checks = [];
    if (src.isFloat) {
      checks.push('x !== x');
      if (dstTy === 'i64') {
        checks.push('x < -9223372036854775808');
        checks.push('x >= 9223372036854775808');
      } else if (dstTy === 'u64') {
        checks.push('x <= -1');
        checks.push('x >= 18446744073709551616');
      } else if (srcTy === 'f32' && dstTy === 'i32') {
        checks.push('x < -2147483648');
        checks.push('x >= 2147483648');
      } else {
        checks.push(`x <= ${dst.min - 1}`);
        checks.push(`x >= ${dst.max + 1}`);
      }
    } else {
      if (BigInt(src.minStr) < BigInt(dst.minStr)) {
        checks.push(`x < ${dst.minStr}`);
      }
      if (BigInt(src.maxStr) > BigInt(dst.maxStr)) {
        if (dstTy === 'i64' && srcTy === 'u64') {
          checks.push('x >= 9223372036854775808');
        } else {
          checks.push(`x > ${dst.maxStr}`);
        }
      }
    }
    if (checks.length > 0) {
      lines.push(`  if (${checks.join(' || ')}) { throw 1; }`);
    }
  }
  if (src.isFloat && !dst.isFloat && !dst.signed) {
    lines.push('  if (x < zS) { return 0; }');
  }
  if (dst.signed && !dst.isFloat && (src.isFloat || BigInt(src.minStr) <= BigInt(dst.minStr))) {
    lines.push(`  if (x <= ${dst.minStr}) { return ${dst.minStr}; }`);
  }
  if (src.signed && !src.isFloat && dst.signed && (dst.isFloat || BigInt(src.minStr) > BigInt(dst.minStr))) {
    lines.push(`  if (x === ${src.minStr}) { return ${src.minStr}; }`);
  }
  const topBitStr = pickMinTopBitStr(src, dst);
  if (src.signed && dst.signed) {
    lines.push('  let neg: bool = false;');
    lines.push(`  let rem: ${srcTy} = x;`);
    lines.push(src.isFloat ? '  if (rem < zS) { neg = true; rem = -rem; }' : '  if (rem < 0) { neg = true; rem = -rem; }');
  } else {
    lines.push(`  let rem: ${srcTy} = x;`);
  }
  lines.push(`  let res: ${dstTy} = 0;`);
  lines.push(`  let bitS: ${srcTy} = ${topBitStr};`);
  lines.push(`  let bitD: ${dstTy} = ${topBitStr};`);
  const loopVar = src.isFloat ? 'bitD' : 'bitS';
  const divS = src.isFloat ? 'twoS' : '2';
  const divD = dst.isFloat ? 'twoD' : '2';
  lines.push(`  while (${loopVar} >= 1) {`);
  lines.push('    if (rem >= bitS) { rem = rem - bitS; res = res + bitD; }');
  lines.push(`    bitS = bitS / ${divS};`);
  lines.push(`    bitD = bitD / ${divD};`);
  lines.push('  }');
  if (src.signed && dst.signed) {
    lines.push('  if (neg) { return -res; }');
  }
  lines.push('  return res;');
  lines.push('}');
  return lines.join('\n');
}
