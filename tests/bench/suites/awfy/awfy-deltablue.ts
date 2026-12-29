// SPDX-License-Identifier: MIT
// @bench-id: awfy-deltablue
// @bench-suite: awfy
// @bench-default-inner: 100
// @bench-fuel: 500000000

const SYM_ABSOLUTE_STRONGEST: i32 = 0;
const SYM_REQUIRED: i32 = 1;
const SYM_STRONG_PREFERRED: i32 = 2;
const SYM_PREFERRED: i32 = 3;
const SYM_STRONG_DEFAULT: i32 = 4;
const SYM_DEFAULT: i32 = 5;
const SYM_WEAK_DEFAULT: i32 = 6;
const SYM_ABSOLUTE_WEAKEST: i32 = 7;

const DIR_NONE: i32 = 0;
const DIR_FORWARD: i32 = 1;
const DIR_BACKWARD: i32 = 2;

function strengthValueOf(sym: i32): i32 {
  if (sym === SYM_ABSOLUTE_STRONGEST) { return -10000; }
  if (sym === SYM_REQUIRED) { return 0; }
  if (sym === SYM_STRONG_PREFERRED) { return 1; }
  if (sym === SYM_PREFERRED) { return 2; }
  if (sym === SYM_STRONG_DEFAULT) { return 3; }
  if (sym === SYM_DEFAULT) { return 4; }
  if (sym === SYM_WEAK_DEFAULT) { return 5; }
  return 6;
}

class Strength {
  arithmeticValue: i32;
  symbolicValue: i32;

  constructor(symbolicValue: i32) {
    this.symbolicValue = symbolicValue;
    this.arithmeticValue = strengthValueOf(symbolicValue);
  }

  sameAs(s: Strength): bool {
    return this.arithmeticValue === s.arithmeticValue;
  }

  stronger(s: Strength): bool {
    return this.arithmeticValue < s.arithmeticValue;
  }

  weaker(s: Strength): bool {
    return this.arithmeticValue > s.arithmeticValue;
  }

  strongest(s: Strength): Strength {
    return s.stronger(this) ? s : this;
  }

  weakest(s: Strength): Strength {
    return s.weaker(this) ? s : this;
  }
}

const STRENGTH_ABSOLUTE_STRONGEST: Strength = new Strength(SYM_ABSOLUTE_STRONGEST);
const STRENGTH_ABSOLUTE_WEAKEST: Strength = new Strength(SYM_ABSOLUTE_WEAKEST);
const STRENGTH_REQUIRED: Strength = new Strength(SYM_REQUIRED);

class Variable {
  value: i32;
  constraints: Constraint[];
  determinedBy: Constraint | null;
  mark: i32;
  walkStrength: Strength;
  stay: bool;

  constructor(value: i32) {
    this.value = value;
    this.constraints = [];
    this.determinedBy = null;
    this.mark = 0;
    this.walkStrength = STRENGTH_ABSOLUTE_WEAKEST;
    this.stay = true;
  }

  addConstraint(c: Constraint): void {
    this.constraints.push(c);
  }

  removeConstraint(c: Constraint): void {
    const out: Constraint[] = [];
    const n: i32 = toI32(this.constraints.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      const cur: Constraint = this.constraints[i];
      if (cur !== c) {
        out.push(cur);
      }
    }
    this.constraints = out;
    if (this.determinedBy === c) {
      this.determinedBy = null;
    }
  }
}

class Constraint {
  strength: Strength;

  constructor(strengthSym: i32) {
    this.strength = new Strength(strengthSym);
  }

  isSatisfied(): bool {
    return false;
  }

  isInput(): bool {
    return false;
  }

  addToGraph(): void {}

  removeFromGraph(): void {}

  chooseMethod(mark: i32): i32 {
    return DIR_NONE;
  }

  execute(): void {}

  markUnsatisfied(): void {}

  getOutput(): Variable | null {
    return null;
  }

  recalculate(): void {}

  inputsKnown(mark: i32): bool {
    return true;
  }

  inputsHasOne(v: Variable): bool {
    return false;
  }

  markInputs(mark: i32): void {}

  addConstraint(planner: Planner): void {
    this.addToGraph();
    planner.incrementalAdd(this);
  }

  destroyConstraint(planner: Planner): void {
    if (this.isSatisfied()) {
      planner.incrementalRemove(this);
    }
    this.removeFromGraph();
  }

  satisfy(mark: i32, planner: Planner): Constraint | null {
    this.chooseMethod(mark);
    if (this.isSatisfied()) {
      this.markInputs(mark);
      const out: Variable | null = this.getOutput();
      if (out === null) {
        return null;
      }
      const overridden: Constraint | null = out.determinedBy;
      if (overridden !== null) {
        overridden.markUnsatisfied();
      }
      out.determinedBy = this;
      if (!planner.addPropagate(this, mark)) {
        return null;
      }
      out.mark = mark;
      return overridden;
    }
    return null;
  }
}

class UnaryConstraint extends Constraint {
  outputVar: Variable;
  satisfied: bool;

  constructor(v: Variable, strengthSym: i32, planner: Planner) {
    super(strengthSym);
    this.outputVar = v;
    this.satisfied = false;
    this.addConstraint(planner);
  }

  override isSatisfied(): bool {
    return this.satisfied;
  }

  override addToGraph(): void {
    this.outputVar.addConstraint(this);
    this.satisfied = false;
  }

  override removeFromGraph(): void {
    this.outputVar.removeConstraint(this);
    this.satisfied = false;
  }

  override chooseMethod(mark: i32): i32 {
    this.satisfied = this.outputVar.mark !== mark && this.strength.stronger(this.outputVar.walkStrength);
    return DIR_NONE;
  }

  override markUnsatisfied(): void {
    this.satisfied = false;
  }

  override getOutput(): Variable | null {
    return this.outputVar;
  }

  override recalculate(): void {
    this.outputVar.walkStrength = this.strength;
    this.outputVar.stay = !this.isInput();
    if (this.outputVar.stay) {
      this.execute();
    }
  }
}

class StayConstraint extends UnaryConstraint {
  constructor(v: Variable, strengthSym: i32, planner: Planner) {
    super(v, strengthSym, planner);
  }

  override execute(): void {}
}

class EditConstraint extends UnaryConstraint {
  constructor(v: Variable, strengthSym: i32, planner: Planner) {
    super(v, strengthSym, planner);
  }

  override isInput(): bool {
    return true;
  }

  override execute(): void {}
}

class BinaryConstraint extends Constraint {
  v1: Variable;
  v2: Variable;
  direction: i32;

  constructor(var1: Variable, var2: Variable, strengthSym: i32) {
    super(strengthSym);
    this.v1 = var1;
    this.v2 = var2;
    this.direction = DIR_NONE;
  }

  override isSatisfied(): bool {
    return this.direction !== DIR_NONE;
  }

  override addToGraph(): void {
    this.v1.addConstraint(this);
    this.v2.addConstraint(this);
    this.direction = DIR_NONE;
  }

  override removeFromGraph(): void {
    this.v1.removeConstraint(this);
    this.v2.removeConstraint(this);
    this.direction = DIR_NONE;
  }

  override chooseMethod(mark: i32): i32 {
    if (this.v1.mark === mark) {
      if (this.v2.mark !== mark && this.strength.stronger(this.v2.walkStrength)) {
        this.direction = DIR_FORWARD;
        return this.direction;
      }
      this.direction = DIR_NONE;
      return this.direction;
    }
    if (this.v2.mark === mark) {
      if (this.v1.mark !== mark && this.strength.stronger(this.v1.walkStrength)) {
        this.direction = DIR_BACKWARD;
        return this.direction;
      }
      this.direction = DIR_NONE;
      return this.direction;
    }
    if (this.v1.walkStrength.weaker(this.v2.walkStrength)) {
      if (this.strength.stronger(this.v1.walkStrength)) {
        this.direction = DIR_BACKWARD;
        return this.direction;
      }
      this.direction = DIR_NONE;
      return this.direction;
    }
    if (this.strength.stronger(this.v2.walkStrength)) {
      this.direction = DIR_FORWARD;
      return this.direction;
    }
    this.direction = DIR_NONE;
    return this.direction;
  }

  override markUnsatisfied(): void {
    this.direction = DIR_NONE;
  }

  override getOutput(): Variable | null {
    return this.direction === DIR_FORWARD ? this.v2 : this.v1;
  }

  getInput(): Variable {
    return this.direction === DIR_FORWARD ? this.v1 : this.v2;
  }

  override markInputs(mark: i32): void {
    this.getInput().mark = mark;
  }

  override inputsKnown(mark: i32): bool {
    const inp: Variable = this.getInput();
    return inp.mark === mark || inp.stay || inp.determinedBy === null;
  }

  override inputsHasOne(v: Variable): bool {
    return this.getInput() === v;
  }

  override recalculate(): void {
    const ihn: Variable = this.getInput();
    const out: Variable = this.direction === DIR_FORWARD ? this.v2 : this.v1;
    out.walkStrength = this.strength.weakest(ihn.walkStrength);
    out.stay = ihn.stay;
    if (out.stay) {
      this.execute();
    }
  }
}

class EqualityConstraint extends BinaryConstraint {
  constructor(var1: Variable, var2: Variable, strengthSym: i32, planner: Planner) {
    super(var1, var2, strengthSym);
    this.addConstraint(planner);
  }

  override execute(): void {
    if (this.direction === DIR_FORWARD) {
      this.v2.value = this.v1.value;
    } else {
      this.v1.value = this.v2.value;
    }
  }
}

class ScaleConstraint extends BinaryConstraint {
  scale: Variable;
  offset: Variable;

  constructor(src: Variable, scale: Variable, offset: Variable, dest: Variable, strengthSym: i32, planner: Planner) {
    super(src, dest, strengthSym);
    this.scale = scale;
    this.offset = offset;
    this.addConstraint(planner);
  }

  override addToGraph(): void {
    this.v1.addConstraint(this);
    this.v2.addConstraint(this);
    this.scale.addConstraint(this);
    this.offset.addConstraint(this);
    this.direction = DIR_NONE;
  }

  override removeFromGraph(): void {
    this.v1.removeConstraint(this);
    this.v2.removeConstraint(this);
    this.scale.removeConstraint(this);
    this.offset.removeConstraint(this);
    this.direction = DIR_NONE;
  }

  override execute(): void {
    if (this.direction === DIR_FORWARD) {
      this.v2.value = this.v1.value * this.scale.value + this.offset.value;
    } else {
      this.v1.value = toI32((this.v2.value - this.offset.value) / this.scale.value);
    }
  }

  override markInputs(mark: i32): void {
    this.getInput().mark = mark;
    this.scale.mark = mark;
    this.offset.mark = mark;
  }

  override inputsKnown(mark: i32): bool {
    const inp: Variable = this.getInput();
    const okIn: bool = inp.mark === mark || inp.stay || inp.determinedBy === null;
    const okSc: bool = this.scale.mark === mark || this.scale.stay || this.scale.determinedBy === null;
    const okOf: bool = this.offset.mark === mark || this.offset.stay || this.offset.determinedBy === null;
    return okIn && okSc && okOf;
  }

  override inputsHasOne(v: Variable): bool {
    return this.getInput() === v || this.scale === v || this.offset === v;
  }

  override recalculate(): void {
    const inp: Variable = this.getInput();
    const out: Variable = this.direction === DIR_FORWARD ? this.v2 : this.v1;
    out.walkStrength = this.strength.weakest(inp.walkStrength);
    out.stay = inp.stay && this.scale.stay && this.offset.stay;
    if (out.stay) {
      this.execute();
    }
  }
}

class Plan {
  list: Constraint[];

  constructor() {
    this.list = [];
  }

  addConstraint(c: Constraint): void {
    this.list.push(c);
  }

  execute(): void {
    const n: i32 = toI32(this.list.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      this.list[i].execute();
    }
  }
}

class Planner {
  currentMark: i32;

  constructor() {
    this.currentMark = 1;
  }

  newMark(): i32 {
    this.currentMark = this.currentMark + 1;
    return this.currentMark;
  }

  incrementalAdd(c: Constraint): void {
    const mark: i32 = this.newMark();
    let overridden: Constraint | null = c.satisfy(mark, this);
    while (overridden !== null) {
      overridden = overridden.satisfy(mark, this);
    }
  }

  incrementalRemove(c: Constraint): void {
    const out: Variable | null = c.getOutput();
    c.markUnsatisfied();
    c.removeFromGraph();
    if (out === null) {
      return;
    }
    const unsatisfied: Constraint[] = this.removePropagateFrom(out);
    const n: i32 = toI32(unsatisfied.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      this.incrementalAdd(unsatisfied[i]);
    }
  }

  extractPlanFromConstraints(constraints: Constraint[]): Plan {
    const sources: Constraint[] = [];
    const n: i32 = toI32(constraints.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      const c: Constraint = constraints[i];
      if (c.isInput() && c.isSatisfied()) {
        sources.push(c);
      }
    }
    return this.makePlan(sources);
  }

  makePlan(sources: Constraint[]): Plan {
    const mark: i32 = this.newMark();
    const plan: Plan = new Plan();
    const todo: Constraint[] = [];
    const sn: i32 = toI32(sources.length);
    for (let i: i32 = 0; i < sn; i = i + 1) {
      todo.push(sources[i]);
    }
    while (toI32(todo.length) > 0) {
      const lastIdx: i32 = toI32(todo.length) - 1;
      const c: Constraint = todo[lastIdx];
      todo.pop();
      const out: Variable | null = c.getOutput();
      if (out !== null && out.mark !== mark && c.inputsKnown(mark)) {
        plan.addConstraint(c);
        out.mark = mark;
        this.addConstraintsConsumingTo(out, todo);
      }
    }
    return plan;
  }

  addPropagate(c: Constraint, mark: i32): bool {
    const todo: Constraint[] = [c];
    while (toI32(todo.length) > 0) {
      const lastIdx: i32 = toI32(todo.length) - 1;
      const d: Constraint = todo[lastIdx];
      todo.pop();
      const out: Variable | null = d.getOutput();
      if (out !== null && out.mark === mark) {
        this.incrementalRemove(c);
        return false;
      }
      d.recalculate();
      if (out !== null) {
        this.addConstraintsConsumingTo(out, todo);
      }
    }
    return true;
  }

  addConstraintsConsumingTo(v: Variable, coll: Constraint[]): void {
    const determiningC: Constraint | null = v.determinedBy;
    const n: i32 = toI32(v.constraints.length);
    for (let i: i32 = 0; i < n; i = i + 1) {
      const c: Constraint = v.constraints[i];
      if (c !== determiningC && c.isSatisfied()) {
        coll.push(c);
      }
    }
  }

  removePropagateFrom(out: Variable): Constraint[] {
    const unsatisfied: Constraint[] = [];
    out.determinedBy = null;
    out.walkStrength = STRENGTH_ABSOLUTE_WEAKEST;
    out.stay = true;
    const todo: Variable[] = [out];
    let head: i32 = 0;
    while (head < toI32(todo.length)) {
      const v: Variable = todo[head];
      head = head + 1;
      const cn: i32 = toI32(v.constraints.length);
      for (let i: i32 = 0; i < cn; i = i + 1) {
        const c: Constraint = v.constraints[i];
        if (!c.isSatisfied()) {
          unsatisfied.push(c);
        }
      }
      const determiningC: Constraint | null = v.determinedBy;
      for (let i: i32 = 0; i < cn; i = i + 1) {
        const nextC: Constraint = v.constraints[i];
        if (nextC !== determiningC && nextC.isSatisfied()) {
          nextC.recalculate();
          const nextOut: Variable | null = nextC.getOutput();
          if (nextOut !== null) {
            todo.push(nextOut);
          }
        }
      }
    }
    // Sort unsatisfied constraints from strongest to weakest (insertion sort, matches AWFY).
    const un: i32 = toI32(unsatisfied.length);
    for (let i: i32 = 1; i < un; i = i + 1) {
      const key: Constraint = unsatisfied[i];
      let j: i32 = i - 1;
      while (j >= 0 && key.strength.stronger(unsatisfied[j].strength)) {
        unsatisfied[j + 1] = unsatisfied[j];
        j = j - 1;
      }
      unsatisfied[j + 1] = key;
    }
    return unsatisfied;
  }

  change(v: Variable, newValue: i32): void {
    const editC: EditConstraint = new EditConstraint(v, SYM_PREFERRED, this);
    const editV: Constraint[] = [editC];
    const plan: Plan = this.extractPlanFromConstraints(editV);
    for (let i: i32 = 0; i < 10; i = i + 1) {
      v.value = newValue;
      plan.execute();
    }
    editC.destroyConstraint(this);
  }
}

function chainTest(n: i32): i32 {
  const planner: Planner = new Planner();
  let prev: Variable | null = null;
  let first: Variable | null = null;
  let last: Variable | null = null;

  for (let i: i32 = 0; i <= n; i = i + 1) {
    const v: Variable = new Variable(0);
    if (prev !== null) {
      new EqualityConstraint(prev, v, SYM_REQUIRED, planner);
    }
    if (i === 0) {
      first = v;
    }
    if (i === n) {
      last = v;
    }
    prev = v;
  }

  if (first === null || last === null) {
    return -1;
  }
  new StayConstraint(last, SYM_STRONG_DEFAULT, planner);
  const editC: EditConstraint = new EditConstraint(first, SYM_PREFERRED, planner);
  const editV: Constraint[] = [editC];
  const plan: Plan = planner.extractPlanFromConstraints(editV);
  for (let i: i32 = 0; i < 100; i = i + 1) {
    first.value = i;
    plan.execute();
    if (last.value !== i) {
      return -1;
    }
  }
  editC.destroyConstraint(planner);
  return last.value;
}

function projectionTest(n: i32): i32 {
  const planner: Planner = new Planner();
  const dests: Variable[] = [];
  const scale: Variable = new Variable(10);
  const offset: Variable = new Variable(1000);

  let src: Variable = new Variable(0);
  let dst: Variable = new Variable(0);
  for (let i: i32 = 0; i < n; i = i + 1) {
    src = new Variable(i);
    dst = new Variable(i);
    dests.push(dst);
    new StayConstraint(src, SYM_DEFAULT, planner);
    new ScaleConstraint(src, scale, offset, dst, SYM_REQUIRED, planner);
  }

  planner.change(src, 17);
  if (dst.value !== 1170) {
    return -1;
  }

  planner.change(dst, 1050);
  if (src.value !== 5) {
    return -1;
  }

  planner.change(scale, 5);
  for (let i: i32 = 0; i < n - 1; i = i + 1) {
    if (dests[i].value !== i * 5 + 1000) {
      return -1;
    }
  }

  planner.change(offset, 2000);
  let sum: i32 = 0;
  for (let i: i32 = 0; i < n - 1; i = i + 1) {
    const val: i32 = dests[i].value;
    if (val !== i * 5 + 2000) {
      return -1;
    }
    sum = wrapI32(sum + val);
  }
  sum = wrapI32(sum + dests[n - 1].value);
  return sum;
}

export function main(inner: i32): i32 {
  const n: i32 = inner < 2 ? 2 : inner;
  const c: i32 = chainTest(n);
  if (c !== 99) {
    return -1;
  }
  const p: i32 = projectionTest(n);
  if (p === -1) {
    return -1;
  }
  return wrapI32(c * 31 + p + n);
}
