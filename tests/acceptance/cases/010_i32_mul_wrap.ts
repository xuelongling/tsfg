// rule: language-guide §2  i32 乘法按 32 位回绕 | expect: ok i32 1410065408
export function main(): i32 { return 100000 * 100000; }
