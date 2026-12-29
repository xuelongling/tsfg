// rule: language-guide §3 字符串方法清单 | expect: ok i32 15
export function main(): i32 {
  const s: string = "AbC abc";
  let ok: i32 = 0;
  if (s.length === 7) { ok = ok + 1; }
  if (s.charCodeAt(0) === 65) { ok = ok + 1; }
  if (s.slice(0, 3) === "AbC") { ok = ok + 1; }
  if (s.substring(4, 7) === "abc") { ok = ok + 1; }
  if (s.indexOf("b") === 1) { ok = ok + 1; }
  if (s.lastIndexOf("b") === 5) { ok = ok + 1; }
  if (s.startsWith("AbC")) { ok = ok + 1; }
  if (s.endsWith("abc")) { ok = ok + 1; }
  if (s.includes("C a")) { ok = ok + 1; }
  if ("ab".repeat(2) === "abab") { ok = ok + 1; }
  if ("  x  ".trim() === "x") { ok = ok + 1; }
  if ("AbC".toUpperCase() === "ABC") { ok = ok + 1; }
  if ("AbC".toLowerCase() === "abc") { ok = ok + 1; }
  if ("ab".concat("cd") === "abcd") { ok = ok + 1; }
  const parts: string[] = "a b c".split(" ");
  if (toI32(parts.length) === 3 && parts[1] === "b") { ok = ok + 1; }
  return ok;
}
