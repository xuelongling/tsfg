// rule: language-guide §2 / cli-and-project §1.1  fuel 计费: 每次函数入口与每次 while 条件求值各 1 | expect: ok i32 3 fuelConsumed 5
export function main(): i32 { let i: i32 = 0; while (i < 3) { i = i + 1; } return i; }
