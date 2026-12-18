// rule: language-guide §2  按位宽推广到其余定宽整数 | expect: ok i32 -128
export function main(): i8 { const a: i8 = 127; return a + 1; }
