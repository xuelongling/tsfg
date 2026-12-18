// rule: language-guide §2  MIN/-1 == MIN | args: -2147483648 | expect: ok i32 -2147483648
export function main(a: i32): i32 { return a / -1; }
