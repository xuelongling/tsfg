// rule: language-guide §6  eval 被禁止 | expect: reject r01-forbid-eval
export function main(): i32 { return eval("1") as i32; }
