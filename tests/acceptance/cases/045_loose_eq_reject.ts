// rule: language-guide §6  宽松相等被禁止 | expect: reject r01-forbid-loose-eq
export function main(a: i32): bool { return a == 3; }
