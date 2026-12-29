// rule: language-guide §4  泛型按具体实参特化 | expect: ok i32 7
function id<T>(x: T): T { return x; }
export function main(): i32 { return id<i32>(7); }
