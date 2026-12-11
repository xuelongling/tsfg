// rule: language-guide §2  浮点到整数先向零截断 | expect: ok i32 3
export function main(): i32 { const a: f64 = 3.9; return toI32(a); }
