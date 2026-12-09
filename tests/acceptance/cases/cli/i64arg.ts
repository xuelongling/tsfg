// rule: cli-and-project §1.1 CLI 参数应支持全部定宽标量 | expect: ok tag 10 i64 2147483648
export function main(a: i64): i64 { return a + 1; }
