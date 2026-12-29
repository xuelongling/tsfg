// rule: language-guide §2  i32 加法回绕，常量折叠不得改成编译错误 | expect: ok i32 -2147483648
export function main(): i32 { return 2147483647 + 1; }
