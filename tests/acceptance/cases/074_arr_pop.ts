// rule: language-guide §3  末尾缩短合法 | expect: ok i32 22
export function main(): i32 { const xs: i32[] = [1, 2, 3]; xs.pop(); return toI32(xs.length) * 10 + xs[1]; }
