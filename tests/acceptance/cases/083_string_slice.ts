// rule: language-guide §4  内置字符串方法 | expect: ok tag 9 str "bc"
export function main(): string { const s: string = "abcdef"; return s.slice(1, 3); }
