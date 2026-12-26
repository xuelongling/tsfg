// rule: language-guide §2  u32 上下文 "0xffffffff" 合法 | expect: ok tag 11 u32 4294967295
export function main(): u32 { return 0xffffffff; }
