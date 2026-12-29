// rule: language-guide §3 StringView 严格 UTF-8 视图（往返） | expect: ok i32 3
export function main(): i32 {
  const s: string = stringFromUtf8(stringView("abc"));
  return toI32(s.length);
}
