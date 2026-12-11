// rule: language-guide §2  运行表达式中的已知 trap 不得改为编译拒绝 | expect: trap r01-t-divide-zero
export function main(): i32 { return 1 / 0; }
