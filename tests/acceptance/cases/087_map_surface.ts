// rule: language-guide §3 集合类型 | expect: ok i32 210
export function main(): i32 {
  const m: Map<string, i32> = new Map<string, i32>();
  m.set("a", 1); m.set("b", 2);
  const hasA: bool = m.has("a");
  const size: i32 = m.size;
  const del: bool = m.delete("a");
  const after: i32 = m.size;
  m.clear();
  const cleared: i32 = m.size;
  if (hasA && del) { return size * 100 + after * 10 + cleared; }
  return -1;
}
