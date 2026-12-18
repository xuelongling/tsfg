// rule: language-guide §3 StringView 暴露 byteLength/byteAt | expect: ok i32 3
export function main(): i32 {
  const v: StringView = stringView("abc");
  const n: u32 = v.byteLength;
  const b0: u8 = v.byteAt(0);
  return toI32(n) + toI32(b0) - 97;
}
