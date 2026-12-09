// rule: language-guide §2  浮点窄化按目标精度就近取偶 | expect: ok tag 13 f32Bits 4b800000
export function main(): f32 { const a: i32 = 16777217; return toF32(a); }
