// rule: language-guide §3  负下标 trap | args: -1 | expect: trap r01-t-bounds
export function main(a: i32): i32 { const xs: i32[] = [10, 20, 30]; return xs[a]; }
