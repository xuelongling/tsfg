// rule: language-guide §3  String 值语义拼接 | expect: ok tag 9 str "abcd"
export function main(): string { const a: string = "ab"; return a + "cd"; }
