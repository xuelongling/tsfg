// rule: language-guide §4  get/set 沿用 TS | expect: ok i32 5
class C { private v: i32 = 1; get x(): i32 { return this.v; } set x(n: i32) { this.v = n; } }
export function main(): i32 { const c: C = new C(); c.x = 5; return c.x; }
