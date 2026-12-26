// rule: language-guide §2  >> 符号扩展, >>> 零填充, 结果仍 i32 | expect: ok i32 -8
export function main(): i32 { return (1 << 31) + (-8 >> 1) + (-8 >>> 1); }
