// rule: language-guide §4  内置字符串方法（大小写转换） | expect: ok tag 9 str "ABC"
export function main(): string { const s: string = "AbC"; return s.toUpperCase(); }
