// rule: language-guide §2  整数截位回绕转换 | expect: ok i32 1
export function main(): i32 { const a: i64 = 4294967297; return wrapI32(a); }
