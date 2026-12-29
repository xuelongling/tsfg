// rule: language-guide §2  等宽标量位重解释 | expect: ok tag 11 u32 1065353216
export function main(): u32 { const f: f32 = 1.0; return f32ToU32Bits(f); }
