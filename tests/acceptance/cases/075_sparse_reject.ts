// rule: language-guide §3  静态已知制造 gap/holes 编译期拒绝 | expect: reject r01-unsupported-expr
export function main(): i32 { const xs: i32[] = [1, , 3]; return xs.length; }
