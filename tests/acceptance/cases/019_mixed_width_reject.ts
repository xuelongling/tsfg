// rule: language-guide §2  普通算术要求同型 | expect: reject r01-d-scalar-type
export function main(): i32 { const a: i32 = 1; const b: i64 = 2; return a + b; }
