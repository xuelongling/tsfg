// rule: language-guide §2 默认 maxDepth = 64 | args: 63 | expect: trap r01-t-depth
function f(n: i32): i32 { if (n === 0) { return 0; } return f(n - 1); }
export function main(n: i32): i32 { return f(n); }
