// rule: language-guide §4  沿用 TS enum | expect: ok i32 1
enum E { A, B }
export function main(): i32 { return E.B; }
