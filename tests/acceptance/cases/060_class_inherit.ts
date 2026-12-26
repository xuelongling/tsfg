// rule: language-guide §4  单继承与覆写 | expect: ok i32 2
class A { f(): i32 { return 1; } }
class B extends A { f(): i32 { return 2; } }
export function main(): i32 { const b: B = new B(); return b.f(); }
