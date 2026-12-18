// rule: language-guide §2 / cli-and-project §1.1  trap 不进用户 catch | args: 0 | expect: trap r01-t-divide-zero
export function main(a: i32): i32 { try { return 1 / a; } catch (e) { return 99; } }
