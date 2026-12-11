// rule: language-guide §2  除零 trap | args: 0 | expect: trap r01-t-divide-zero
export function main(a: i32): i32 { return 100 / a; }
