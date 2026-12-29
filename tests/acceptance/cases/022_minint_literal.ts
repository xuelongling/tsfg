// rule: language-guide §2  一元负号作用于字面量时检查整体范围 | expect: ok i32 -2147483648
export function main(): i32 { return -2147483648; }
