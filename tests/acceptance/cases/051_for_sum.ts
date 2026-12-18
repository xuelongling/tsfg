// rule: language-guide §4  沿用 TS for 语句 | expect: ok i32 3
export function main(): i32 { let s: i32 = 0; for (let i: i32 = 0; i < 3; i = i + 1) { s = s + i; } return s; }
