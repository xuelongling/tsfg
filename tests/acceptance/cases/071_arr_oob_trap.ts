// rule: language-guide §3/§6  缺失/越界读在原生访问前 trap | args: 3 | expect: trap r01-t-bounds
export function main(a: i32): i32 { const xs: i32[] = [10, 20, 30]; return xs[a]; }
