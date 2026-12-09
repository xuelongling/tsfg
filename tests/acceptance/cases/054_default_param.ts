// rule: language-guide §4  默认参数在省略时触发 | expect: ok i32 15
function add(a: i32, b: i32 = 10): i32 { return a + b; }
export function main(): i32 { return add(5); }
