// rule: language-guide §2  0xffffffff 不自动解释为 -1 | expect: reject r01-d-integer-range
export function main(): i32 { return 0xffffffff; }
