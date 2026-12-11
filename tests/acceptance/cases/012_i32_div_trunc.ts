// rule: language-guide §2  除法向零截断、余数符号随被除数 | expect: ok i32 -301
export function main(): i32 { return (-7 / 2) * 100 + (-7 % 2); }
