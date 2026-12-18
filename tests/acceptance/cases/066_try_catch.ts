// rule: language-guide §4  普通 throw/catch/finally | expect: ok i32 2
export function main(): i32 { try { throw 1; } catch (e) { return 2; } finally { } }
