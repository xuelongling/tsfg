// rule: cli-and-project §1.1  语法错误定位 | expect: reject TS1109
export function main(): i32 { return (1 + ; }
