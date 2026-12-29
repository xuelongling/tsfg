// rule: language-guide §2 @system 内禁止宿主 I/O | expect: reject r10-kernel-illegal-effect
@system
function upd(): i32 { console.log("nope"); return 1; }
export function main(): i32 { return upd(); }
