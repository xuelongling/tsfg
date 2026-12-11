// rule: language-guide §2 / cli-and-project §1.1  超过活动调用深度先拒绝 | expect: trap r01-t-depth
function down(n: i32): i32 { if (n <= 0) { return 0; } return down(n - 1); }
export function main(): i32 { return down(100000); }
