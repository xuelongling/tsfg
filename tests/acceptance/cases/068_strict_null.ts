// rule: language-guide §4  严格空值检查 | expect: ok i32 1
export function main(): i32 { let s: string | null = null; if (s === null) { return 1; } return 2; }
