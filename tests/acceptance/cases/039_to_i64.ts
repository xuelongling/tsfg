// rule: language-guide §2  无损加宽转换 | expect: ok tag 10 i64 7
export function main(): i64 { const a: i32 = 7; return toI64(a); }
