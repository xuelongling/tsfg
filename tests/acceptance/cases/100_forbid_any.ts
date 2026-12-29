// rule: language-guide §6  any 被禁止 | expect: reject r01-forbid-any
export function main(): i32 { let a: any = 1; return a as i32; }
