// rule: language-guide §3 集合类型 | expect: ok i32 2
export function main(): i32 {
  const s: Set<i32> = new Set<i32>();
  s.add(1); s.add(2); s.add(1);
  const n: i32 = s.size;
  const has: bool = s.has(2);
  const del: bool = s.delete(1);
  if (has && del) { return n; }
  return -1;
}
