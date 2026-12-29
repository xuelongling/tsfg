// rule: language-guide §2  MIN%-1 == 0 | args: -2147483648 | expect: ok i32 0
export function main(a: i32): i32 { return a % -1; }
