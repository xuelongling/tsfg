// rule: language-guide §2  && 短路: 右侧 trap 不得触发 | args: 0 | expect: ok tag 2 bool false
export function main(a: i32): bool { return false && (1 / a === 0); }
