// rule: language-guide §4  while + 简单赋值 | expect: ok i32 3
export function main(): i32 { let i: i32 = 0; let s: i32 = 0; while (i < 3) { s = s + i; i = i + 1; } return s; }
