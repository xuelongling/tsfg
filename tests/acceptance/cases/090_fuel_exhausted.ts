// rule: language-guide §2 / cli-and-project §1.1  fuel 耗尽 trap | fuel: 20 | expect: trap r01-t-fuel
export function main(): i32 { let i: i32 = 0; while (i < 1000) { i = i + 1; } return i; }
