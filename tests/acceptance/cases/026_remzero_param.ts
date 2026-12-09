// rule: language-guide §2  余零 trap | args: 0 | expect: trap r01-t-remainder-zero
export function main(a: i32): i32 { return 100 % a; }
