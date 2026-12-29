// rule: language-guide §2 / cli-and-project §1.1  宿主效果必须可观察，或结构化失败 | expect: stdout 含 "hello"
export function main(): i32 { console.log("hello"); return 1; }
