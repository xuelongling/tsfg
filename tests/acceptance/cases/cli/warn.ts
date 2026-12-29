// rule: cli-and-project §1.1 console.warn 写 stderr | expect: stderr 含 "W"
export function main(): i32 { console.warn("W-warning"); return 0; }
