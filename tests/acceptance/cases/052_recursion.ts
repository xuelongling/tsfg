// rule: language-guide §4  直接递归 | expect: ok i32 120
function fact(n: i32): i32 { if (n <= 1) { return 1; } return n * fact(n - 1); }
export function main(): i32 { return fact(5); }
