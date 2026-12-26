// rule: language-guide §4  普通 class 为引用类型，字段固定 | expect: ok i32 1
class P { x: i32 = 1; get(): i32 { return this.x; } }
export function main(): i32 { const p: P = new P(); return p.get(); }
