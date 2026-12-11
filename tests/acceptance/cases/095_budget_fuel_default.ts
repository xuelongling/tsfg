// rule: language-guide §2 默认 fuel = 100000，超限应触发 r01-t-fuel | args: 99998 | expect: trap r01-t-fuel
export function main(n: i32): i32 { let i: i32 = 0; while (i < n) { i = i + 1; } return i; }
