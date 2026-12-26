// rule: language-guide §2  移位计数 0..31 合法 | args: 31 | expect: ok i32 -2147483648
export function main(a: i32): i32 { return 1 << a; }
