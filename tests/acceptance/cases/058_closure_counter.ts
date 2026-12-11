// rule: language-guide §4  闭包捕获逻辑绑定、写入可见 | expect: ok i32 3
export function main(): i32 { let n: i32 = 1; const f = (): i32 => { n = n + 1; return n; }; f(); return f(); }
