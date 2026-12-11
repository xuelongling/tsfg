// rule: language-guide §3  末尾追加合法 | expect: ok i32 2
export function main(): i32 { const xs: i32[] = []; xs.push(1); xs.push(2); return toI32(xs.length); }
