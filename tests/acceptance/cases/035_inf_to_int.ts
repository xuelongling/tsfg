// rule: language-guide §2  浮点转整无穷 trap | expect: trap r01-t-narrow
export function main(): i32 { const z: f64 = 0.0; return toI32(1.0 / z); }
