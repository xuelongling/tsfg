// rule: language-guide §3  无动态构造入口（记录为能力缺口） | expect: reject r01-unsupported-expr
export function main(): i32 { const xs: i32[] = new Array<i32>(3); return xs.length; }
