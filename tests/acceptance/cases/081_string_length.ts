// rule: language-guide §3  length 为 UTF-16 码元数 | expect: ok i32 4
export function main(): i32 { const a: string = "abcd"; return a.length; }
