// rule: language-guide §2  移位计数越界 trap | args: 32 | expect: trap r01-t-shift-count
export function main(a: i32): i32 { return 1 << a; }
