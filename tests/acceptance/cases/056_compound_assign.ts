// rule: language-guide §4  复合赋值与自增沿用 TS | expect: ok i32 4
export function main(): i32 { let a: i32 = 1; a += 2; a++; return a; }
