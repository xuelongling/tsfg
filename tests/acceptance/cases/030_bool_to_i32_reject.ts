// rule: language-guide §2  u8 0/1 不构成源码整数到 bool 的隐式转换 | expect: reject r01-d-scalar-type
export function main(): i32 { const a: i32 = true; return a; }
