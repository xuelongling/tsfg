// rule: language-guide §2  浮点除零产生无穷，不 trap | expect: ok tag 4 f64Bits 7ff0000000000000
export function main(): f64 { const z: f64 = 0.0; return 1.0 / z; }
