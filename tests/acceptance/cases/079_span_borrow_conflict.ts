// rule: language-guide §3  活跃 Span 借用期间禁止结构性变更 | expect: reject r01-span-borrow-conflict
export function main(): i32 { const xs: i32[] = [1, 2, 3]; const s: ReadSpan<i32> = readSpan(xs, 0, 2); xs.push(4); return s[0]; }
