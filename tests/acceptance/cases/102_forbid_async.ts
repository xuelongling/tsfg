// rule: language-guide §6  未接入能力须报告能力状态 | expect: reject r01-unsupported-async
async function f(): Promise<i32> { return 1; }
export function main(): i32 { return 1; }
