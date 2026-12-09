// rule: language-guide §4  optional parameter | expect: ok i32 1
function f(a: i32, b?: i32): i32 { return a; }
export function main(): i32 { return f(1); }
