// rule: language-guide §3 字符串保持 UTF-16 码元语义 | expect: ok i32 42
export function main(): i32 {
  const s: string = "😀ab";
  const len: i32 = s.length;
  const subLen: i32 = s.slice(0, 2).length;
  if (subLen === 1) { return 1; }
  return len * 10 + subLen;
}
