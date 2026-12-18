// rule: cli-and-project §1.1 实参类型应匹配形参 | expect: 类型不符时拒绝
export function main(a: i32): i32 { return a * 2; }
