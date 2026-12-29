// rule: language-guide §2  负移位计数 trap | args: -1 | expect: trap r01-t-shift-count
export function main(a: i32): i32 { return 1 << a; }
