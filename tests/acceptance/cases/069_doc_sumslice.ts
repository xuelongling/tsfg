// rule: language-guide §3（文档原样示例） | expect: ok i32 5
export function sumSlice(data: i32[], start: u32, len: u32): i32 {
  const view: ReadSpan<i32> = readSpan(data, start, len);
  let total: i32 = 0;
  for (let i: u32 = 0; i < view.length; i++) {
    total = (total + view[i]) as i32;
  }
  return total;
}
export function main(): i32 { const xs: i32[] = [1, 2, 3, 4]; return sumSlice(xs, 1, 2); }
