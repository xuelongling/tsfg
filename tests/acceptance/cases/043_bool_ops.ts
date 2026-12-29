// rule: language-guide §2  &&/||/! 产生 bool | expect: ok tag 2 bool true
export function main(): bool { return (1 < 2) && !(2 < 1) || false; }
