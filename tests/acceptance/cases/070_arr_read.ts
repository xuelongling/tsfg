// rule: language-guide §3  密集数组下标读返回 T | args: 1 | expect: ok i32 20
export function main(a: i32): i32 { const xs: i32[] = [10, 20, 30]; return xs[a]; }
