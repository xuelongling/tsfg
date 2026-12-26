// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"

#include <cstdint>
#include <memory>
#include <vector>

namespace {

constexpr int32_t SYM_ABSOLUTE_STRONGEST = 0;
constexpr int32_t SYM_REQUIRED = 1;
constexpr int32_t SYM_STRONG_PREFERRED = 2;
constexpr int32_t SYM_PREFERRED = 3;
constexpr int32_t SYM_STRONG_DEFAULT = 4;
constexpr int32_t SYM_DEFAULT = 5;
constexpr int32_t SYM_WEAK_DEFAULT = 6;
constexpr int32_t SYM_ABSOLUTE_WEAKEST = 7;

constexpr int32_t DIR_NONE = 0;
constexpr int32_t DIR_FORWARD = 1;
constexpr int32_t DIR_BACKWARD = 2;

static int32_t strength_value_of(int32_t sym) {
  switch (sym) {
    case SYM_ABSOLUTE_STRONGEST: return -10000;
    case SYM_REQUIRED: return 0;
    case SYM_STRONG_PREFERRED: return 1;
    case SYM_PREFERRED: return 2;
    case SYM_STRONG_DEFAULT: return 3;
    case SYM_DEFAULT: return 4;
    case SYM_WEAK_DEFAULT: return 5;
    default: return 6;
  }
}

struct Strength {
  int32_t arithmeticValue;
  int32_t symbolicValue;

  explicit Strength(int32_t sym)
      : arithmeticValue(strength_value_of(sym)), symbolicValue(sym) {}

  bool sameAs(const Strength& s) const { return arithmeticValue == s.arithmeticValue; }
  bool stronger(const Strength& s) const { return arithmeticValue < s.arithmeticValue; }
  bool weaker(const Strength& s) const { return arithmeticValue > s.arithmeticValue; }
  Strength strongest(const Strength& s) const { return s.stronger(*this) ? s : *this; }
  Strength weakest(const Strength& s) const { return s.weaker(*this) ? s : *this; }
};

static const Strength STRENGTH_ABSOLUTE_WEAKEST(SYM_ABSOLUTE_WEAKEST);

class Constraint;
class Planner;

class Variable {
 public:
  int32_t value;
  std::vector<Constraint*> constraints;
  Constraint* determinedBy;
  int32_t mark;
  Strength walkStrength;
  bool stay;

  explicit Variable(int32_t v)
      : value(v),
        determinedBy(nullptr),
        mark(0),
        walkStrength(STRENGTH_ABSOLUTE_WEAKEST),
        stay(true) {}

  void addConstraint(Constraint* c) { constraints.push_back(c); }

  void removeConstraint(Constraint* c) {
    std::vector<Constraint*> out;
    out.reserve(constraints.size());
    for (Constraint* cur : constraints) {
      if (cur != c) {
        out.push_back(cur);
      }
    }
    constraints.swap(out);
    if (determinedBy == c) {
      determinedBy = nullptr;
    }
  }
};

class Constraint {
 public:
  Strength strength;

  explicit Constraint(int32_t sym) : strength(sym) {}
  virtual ~Constraint() = default;

  virtual bool isSatisfied() const { return false; }
  virtual bool isInput() const { return false; }
  virtual void addToGraph() {}
  virtual void removeFromGraph() {}
  virtual int32_t chooseMethod(int32_t mark) { (void)mark; return DIR_NONE; }
  virtual void execute() {}
  virtual void markUnsatisfied() {}
  virtual Variable* getOutput() const { return nullptr; }
  virtual void recalculate() {}
  virtual bool inputsKnown(int32_t mark) const { (void)mark; return true; }
  virtual bool inputsHasOne(Variable* v) const { (void)v; return false; }
  virtual void markInputs(int32_t mark) { (void)mark; }

  void addConstraint(Planner* planner);
  void destroyConstraint(Planner* planner);
  Constraint* satisfy(int32_t mark, Planner* planner);
};

class Plan {
 public:
  std::vector<Constraint*> list;

  void addConstraint(Constraint* c) { list.push_back(c); }
  void execute() {
    for (Constraint* c : list) {
      c->execute();
    }
  }
};

class Planner {
 public:
  int32_t currentMark = 1;
  std::vector<std::unique_ptr<Variable>> ownedVars;
  std::vector<std::unique_ptr<Constraint>> ownedConstraints;

  Variable* makeVar(int32_t v) {
    ownedVars.push_back(std::make_unique<Variable>(v));
    return ownedVars.back().get();
  }

  template <typename T, typename... Args>
  T* makeConstraint(Args&&... args) {
    auto ptr = std::make_unique<T>(std::forward<Args>(args)...);
    T* raw = ptr.get();
    ownedConstraints.push_back(std::move(ptr));
    return raw;
  }

  int32_t newMark() {
    currentMark += 1;
    return currentMark;
  }

  void incrementalAdd(Constraint* c) {
    int32_t mark = newMark();
    Constraint* overridden = c->satisfy(mark, this);
    while (overridden != nullptr) {
      overridden = overridden->satisfy(mark, this);
    }
  }

  void incrementalRemove(Constraint* c) {
    Variable* out = c->getOutput();
    c->markUnsatisfied();
    c->removeFromGraph();
    if (out == nullptr) return;
    std::vector<Constraint*> unsatisfied = removePropagateFrom(out);
    for (Constraint* u : unsatisfied) {
      incrementalAdd(u);
    }
  }

  Plan extractPlanFromConstraints(const std::vector<Constraint*>& constraints) {
    std::vector<Constraint*> sources;
    for (Constraint* c : constraints) {
      if (c->isInput() && c->isSatisfied()) {
        sources.push_back(c);
      }
    }
    return makePlan(sources);
  }

  Plan makePlan(const std::vector<Constraint*>& sources) {
    int32_t mark = newMark();
    Plan plan;
    std::vector<Constraint*> todo = sources;
    while (!todo.empty()) {
      Constraint* c = todo.back();
      todo.pop_back();
      Variable* out = c->getOutput();
      if (out != nullptr && out->mark != mark && c->inputsKnown(mark)) {
        plan.addConstraint(c);
        out->mark = mark;
        addConstraintsConsumingTo(out, todo);
      }
    }
    return plan;
  }

  bool addPropagate(Constraint* c, int32_t mark) {
    std::vector<Constraint*> todo;
    todo.push_back(c);
    while (!todo.empty()) {
      Constraint* d = todo.back();
      todo.pop_back();
      Variable* out = d->getOutput();
      if (out != nullptr && out->mark == mark) {
        incrementalRemove(c);
        return false;
      }
      d->recalculate();
      if (out != nullptr) {
        addConstraintsConsumingTo(out, todo);
      }
    }
    return true;
  }

  void addConstraintsConsumingTo(Variable* v, std::vector<Constraint*>& coll) {
    Constraint* determiningC = v->determinedBy;
    for (Constraint* c : v->constraints) {
      if (c != determiningC && c->isSatisfied()) {
        coll.push_back(c);
      }
    }
  }

  std::vector<Constraint*> removePropagateFrom(Variable* out) {
    std::vector<Constraint*> unsatisfied;
    out->determinedBy = nullptr;
    out->walkStrength = STRENGTH_ABSOLUTE_WEAKEST;
    out->stay = true;
    std::vector<Variable*> todo;
    todo.push_back(out);
    size_t head = 0;
    while (head < todo.size()) {
      Variable* v = todo[head++];
      for (Constraint* c : v->constraints) {
        if (!c->isSatisfied()) {
          unsatisfied.push_back(c);
        }
      }
      Constraint* determiningC = v->determinedBy;
      for (Constraint* nextC : v->constraints) {
        if (nextC != determiningC && nextC->isSatisfied()) {
          nextC->recalculate();
          Variable* nextOut = nextC->getOutput();
          if (nextOut != nullptr) {
            todo.push_back(nextOut);
          }
        }
      }
    }
    for (size_t i = 1; i < unsatisfied.size(); ++i) {
      Constraint* key = unsatisfied[i];
      int32_t j = static_cast<int32_t>(i) - 1;
      while (j >= 0 && key->strength.stronger(unsatisfied[static_cast<size_t>(j)]->strength)) {
        unsatisfied[static_cast<size_t>(j + 1)] = unsatisfied[static_cast<size_t>(j)];
        j -= 1;
      }
      unsatisfied[static_cast<size_t>(j + 1)] = key;
    }
    return unsatisfied;
  }

  void change(Variable* v, int32_t newValue);
};

void Constraint::addConstraint(Planner* planner) {
  addToGraph();
  planner->incrementalAdd(this);
}

void Constraint::destroyConstraint(Planner* planner) {
  if (isSatisfied()) {
    planner->incrementalRemove(this);
  }
  removeFromGraph();
}

Constraint* Constraint::satisfy(int32_t mark, Planner* planner) {
  chooseMethod(mark);
  if (isSatisfied()) {
    markInputs(mark);
    Variable* out = getOutput();
    if (out == nullptr) return nullptr;
    Constraint* overridden = out->determinedBy;
    if (overridden != nullptr) {
      overridden->markUnsatisfied();
    }
    out->determinedBy = this;
    if (!planner->addPropagate(this, mark)) {
      return nullptr;
    }
    out->mark = mark;
    return overridden;
  }
  return nullptr;
}

class UnaryConstraint : public Constraint {
 public:
  Variable* outputVar;
  bool satisfied;

  UnaryConstraint(Variable* v, int32_t sym, Planner* planner)
      : Constraint(sym), outputVar(v), satisfied(false) {
    addConstraint(planner);
  }

  bool isSatisfied() const override { return satisfied; }
  void addToGraph() override {
    outputVar->addConstraint(this);
    satisfied = false;
  }
  void removeFromGraph() override {
    outputVar->removeConstraint(this);
    satisfied = false;
  }
  int32_t chooseMethod(int32_t mark) override {
    satisfied = (outputVar->mark != mark) && strength.stronger(outputVar->walkStrength);
    return DIR_NONE;
  }
  void markUnsatisfied() override { satisfied = false; }
  Variable* getOutput() const override { return outputVar; }
  void recalculate() override {
    outputVar->walkStrength = strength;
    outputVar->stay = !isInput();
    if (outputVar->stay) execute();
  }
};

class StayConstraint : public UnaryConstraint {
 public:
  StayConstraint(Variable* v, int32_t sym, Planner* planner)
      : UnaryConstraint(v, sym, planner) {}
  void execute() override {}
};

class EditConstraint : public UnaryConstraint {
 public:
  EditConstraint(Variable* v, int32_t sym, Planner* planner)
      : UnaryConstraint(v, sym, planner) {}
  bool isInput() const override { return true; }
  void execute() override {}
};

class BinaryConstraint : public Constraint {
 public:
  Variable* v1;
  Variable* v2;
  int32_t direction;

  BinaryConstraint(Variable* a, Variable* b, int32_t sym)
      : Constraint(sym), v1(a), v2(b), direction(DIR_NONE) {}

  bool isSatisfied() const override { return direction != DIR_NONE; }
  void addToGraph() override {
    v1->addConstraint(this);
    v2->addConstraint(this);
    direction = DIR_NONE;
  }
  void removeFromGraph() override {
    v1->removeConstraint(this);
    v2->removeConstraint(this);
    direction = DIR_NONE;
  }
  int32_t chooseMethod(int32_t mark) override {
    if (v1->mark == mark) {
      direction = (v2->mark != mark && strength.stronger(v2->walkStrength)) ? DIR_FORWARD : DIR_NONE;
      return direction;
    }
    if (v2->mark == mark) {
      direction = (v1->mark != mark && strength.stronger(v1->walkStrength)) ? DIR_BACKWARD : DIR_NONE;
      return direction;
    }
    if (v1->walkStrength.weaker(v2->walkStrength)) {
      direction = strength.stronger(v1->walkStrength) ? DIR_BACKWARD : DIR_NONE;
      return direction;
    }
    direction = strength.stronger(v2->walkStrength) ? DIR_FORWARD : DIR_NONE;
    return direction;
  }
  void markUnsatisfied() override { direction = DIR_NONE; }
  Variable* getOutput() const override { return direction == DIR_FORWARD ? v2 : v1; }
  Variable* getInput() const { return direction == DIR_FORWARD ? v1 : v2; }
  void markInputs(int32_t mark) override { getInput()->mark = mark; }
  bool inputsKnown(int32_t mark) const override {
    Variable* inp = getInput();
    return inp->mark == mark || inp->stay || inp->determinedBy == nullptr;
  }
  bool inputsHasOne(Variable* v) const override { return getInput() == v; }
  void recalculate() override {
    Variable* ihn = getInput();
    Variable* out = direction == DIR_FORWARD ? v2 : v1;
    out->walkStrength = strength.weakest(ihn->walkStrength);
    out->stay = ihn->stay;
    if (out->stay) execute();
  }
};

class EqualityConstraint : public BinaryConstraint {
 public:
  EqualityConstraint(Variable* a, Variable* b, int32_t sym, Planner* planner)
      : BinaryConstraint(a, b, sym) {
    addConstraint(planner);
  }
  void execute() override {
    if (direction == DIR_FORWARD) {
      v2->value = v1->value;
    } else {
      v1->value = v2->value;
    }
  }
};

class ScaleConstraint : public BinaryConstraint {
 public:
  Variable* scale;
  Variable* offset;

  ScaleConstraint(Variable* src, Variable* sc, Variable* off, Variable* dst, int32_t sym, Planner* planner)
      : BinaryConstraint(src, dst, sym), scale(sc), offset(off) {
    addConstraint(planner);
  }
  void addToGraph() override {
    v1->addConstraint(this);
    v2->addConstraint(this);
    scale->addConstraint(this);
    offset->addConstraint(this);
    direction = DIR_NONE;
  }
  void removeFromGraph() override {
    v1->removeConstraint(this);
    v2->removeConstraint(this);
    scale->removeConstraint(this);
    offset->removeConstraint(this);
    direction = DIR_NONE;
  }
  void execute() override {
    if (direction == DIR_FORWARD) {
      v2->value = v1->value * scale->value + offset->value;
    } else {
      v1->value = (v2->value - offset->value) / scale->value;
    }
  }
  void markInputs(int32_t mark) override {
    getInput()->mark = mark;
    scale->mark = mark;
    offset->mark = mark;
  }
  bool inputsKnown(int32_t mark) const override {
    Variable* inp = getInput();
    bool okIn = inp->mark == mark || inp->stay || inp->determinedBy == nullptr;
    bool okSc = scale->mark == mark || scale->stay || scale->determinedBy == nullptr;
    bool okOf = offset->mark == mark || offset->stay || offset->determinedBy == nullptr;
    return okIn && okSc && okOf;
  }
  bool inputsHasOne(Variable* v) const override {
    return getInput() == v || scale == v || offset == v;
  }
  void recalculate() override {
    Variable* inp = getInput();
    Variable* out = direction == DIR_FORWARD ? v2 : v1;
    out->walkStrength = strength.weakest(inp->walkStrength);
    out->stay = inp->stay && scale->stay && offset->stay;
    if (out->stay) execute();
  }
};

void Planner::change(Variable* v, int32_t newValue) {
  EditConstraint* editC = makeConstraint<EditConstraint>(v, SYM_PREFERRED, this);
  std::vector<Constraint*> editV = {editC};
  Plan plan = extractPlanFromConstraints(editV);
  for (int32_t i = 0; i < 10; ++i) {
    v->value = newValue;
    plan.execute();
  }
  editC->destroyConstraint(this);
}

static int32_t chainTest(int32_t n) {
  Planner planner;
  Variable* prev = nullptr;
  Variable* first = nullptr;
  Variable* last = nullptr;

  for (int32_t i = 0; i <= n; ++i) {
    Variable* v = planner.makeVar(0);
    if (prev != nullptr) {
      planner.makeConstraint<EqualityConstraint>(prev, v, SYM_REQUIRED, &planner);
    }
    if (i == 0) first = v;
    if (i == n) last = v;
    prev = v;
  }

  if (first == nullptr || last == nullptr) return -1;
  planner.makeConstraint<StayConstraint>(last, SYM_STRONG_DEFAULT, &planner);
  EditConstraint* editC = planner.makeConstraint<EditConstraint>(first, SYM_PREFERRED, &planner);
  std::vector<Constraint*> editV = {editC};
  Plan plan = planner.extractPlanFromConstraints(editV);
  for (int32_t i = 0; i < 100; ++i) {
    first->value = i;
    plan.execute();
    if (last->value != i) return -1;
  }
  editC->destroyConstraint(&planner);
  return last->value;
}

static int32_t projectionTest(int32_t n) {
  Planner planner;
  std::vector<Variable*> dests;
  dests.reserve(static_cast<size_t>(n));
  Variable* scale = planner.makeVar(10);
  Variable* offset = planner.makeVar(1000);

  Variable* src = nullptr;
  Variable* dst = nullptr;
  for (int32_t i = 0; i < n; ++i) {
    src = planner.makeVar(i);
    dst = planner.makeVar(i);
    dests.push_back(dst);
    planner.makeConstraint<StayConstraint>(src, SYM_DEFAULT, &planner);
    planner.makeConstraint<ScaleConstraint>(src, scale, offset, dst, SYM_REQUIRED, &planner);
  }

  planner.change(src, 17);
  if (dst->value != 1170) return -1;

  planner.change(dst, 1050);
  if (src->value != 5) return -1;

  planner.change(scale, 5);
  for (int32_t i = 0; i < n - 1; ++i) {
    if (dests[static_cast<size_t>(i)]->value != i * 5 + 1000) return -1;
  }

  planner.change(offset, 2000);
  uint32_t sum = 0;
  for (int32_t i = 0; i < n - 1; ++i) {
    int32_t val = dests[static_cast<size_t>(i)]->value;
    if (val != i * 5 + 2000) return -1;
    sum += static_cast<uint32_t>(val);
  }
  sum += static_cast<uint32_t>(dests[static_cast<size_t>(n - 1)]->value);
  return static_cast<int32_t>(sum);
}

}  // namespace

static int32_t bench_main(int32_t inner) {
  int32_t n = inner < 2 ? 2 : inner;
  int32_t c = chainTest(n);
  if (c != 99) return -1;
  int32_t p = projectionTest(n);
  if (p == -1) return -1;
  uint32_t acc = static_cast<uint32_t>(c) * 31u + static_cast<uint32_t>(p) + static_cast<uint32_t>(n);
  return static_cast<int32_t>(acc);
}

TSFG_BENCH_MAIN(bench_main)
