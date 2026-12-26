// rule: language-guide §4  条件表达式 | args: 0 | expect: ok i32 -1
export function main(a: i32): i32 { return a > 0 ? 1 : -1; }
