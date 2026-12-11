// rule: language-guide §2  正字面量超范围为编译错误 | expect: reject r01-d-integer-range
export function main(): i32 { return 2147483648; }
