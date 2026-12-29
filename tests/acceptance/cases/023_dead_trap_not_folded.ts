// rule: language-guide §2  不提前触发未执行路径的 trap | expect: ok i32 7
export function main(): i32 { if (false) { return 1 / 0; } return 7; }
