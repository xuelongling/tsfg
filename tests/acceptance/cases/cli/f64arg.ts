// rule: cli-and-project §1.1 CLI 参数应支持 f64 | expect: ok tag 4 f64Bits 4004000000000000
export function main(a: f64): f64 { return a * 2.0; }
