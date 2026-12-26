// rule: language-guide §3  Span 越界结构化 trap | expect: trap r01-t-bounds
export function main(): i32 { const xs: i32[] = [1, 2, 3]; const s: ReadSpan<i32> = readSpan(xs, 1, 5); return s[0]; }
