// rule: language-guide §2  NaN 结果为 quiet NaN | expect: ok tag 4 f64Bits 7ff8000000000000
export function main(): f64 { const z: f64 = 0.0; return z / z; }
