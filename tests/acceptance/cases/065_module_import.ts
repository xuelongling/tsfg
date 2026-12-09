// rule: language-guide §4  静态 import live binding | expect: ok i32 10
import { twice, K } from "./mod/math";
export function main(): i32 { return twice(K); }
