// rule: language-guide §4  interface 无运行时对象 | expect: ok i32 3
interface P { x: i32; }
export function main(): i32 { const p: P = { x: 3 }; return p.x; }
