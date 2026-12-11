// rule: language-guide §2.1 转换入口（to*/checked/wrap/bitcast 四种形式） | expect: ok i32 903
export function main(): i32 {
  const a: i64 = 300;
  const b: i32 = toI32(a);
  const c: i32 = i32Checked(a);
  const d: i32 = checked_i32_from_i64(a);
  const big: i64 = 4294967297;
  const e: i32 = wrapI32(big);
  const f: u32 = f32ToU32Bits(1.0);
  const g: f32 = u32BitsToF32(f);
  let ok: i32 = 0;
  if (f === 1065353216) { ok = ok + 1; }
  if (g === 1.0) { ok = ok + 1; }
  return b + c + d + e + ok;
}
