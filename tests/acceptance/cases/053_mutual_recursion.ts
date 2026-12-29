// rule: language-guide §4  相互递归 + 前向调用 | expect: ok i32 1
function isEven(n: i32): bool { if (n === 0) { return true; } return isOdd(n - 1); }
function isOdd(n: i32): bool { if (n === 0) { return false; } return isEven(n - 1); }
export function main(): i32 { if (isEven(10)) { return 1; } return 0; }
