// rule: language-guide §2  范围检查转换越界 trap | expect: trap r01-t-narrow
export function main(): i32 { const a: i64 = 4294967297; return toI32(a); }
