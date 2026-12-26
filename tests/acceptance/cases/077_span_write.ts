// rule: language-guide §3  Span 串行写入对视图可见 | expect: ok i32 9
export function main(): i32 { const xs: i32[] = [1, 2, 3]; const s: Span<i32> = mutSpan(xs, 0, 2); s[0] = 9; return xs[0]; }
