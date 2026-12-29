// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"
#include <cstdint>
#include <vector>

namespace {

class Element {
public:
  int32_t val;
  Element *next;

  explicit Element(int32_t v) : val(v), next(nullptr) {}

  int32_t length() const {
    if (next == nullptr) {
      return 1;
    }
    return 1 + next->length();
  }
};

Element *makeList(int32_t length, std::vector<Element *> &owned) {
  if (length == 0) {
    return nullptr;
  }
  Element *e = new Element(length);
  owned.push_back(e);
  e->next = makeList(length - 1, owned);
  return e;
}

bool isShorterThan(const Element *x, const Element *y) {
  const Element *xTail = x;
  const Element *yTail = y;

  while (yTail != nullptr) {
    if (xTail == nullptr) {
      return true;
    }
    xTail = xTail->next;
    yTail = yTail->next;
  }
  return false;
}

Element *tail(Element *x, Element *y, Element *z) {
  if (isShorterThan(y, x)) {
    Element *xn = x != nullptr ? x->next : nullptr;
    Element *yn = y != nullptr ? y->next : nullptr;
    Element *zn = z != nullptr ? z->next : nullptr;
    return tail(
        tail(xn, y, z),
        tail(yn, z, x),
        tail(zn, x, y));
  }
  return z;
}

int32_t listOnce() {
  std::vector<Element *> owned;
  owned.reserve(32);
  Element *result = tail(
      makeList(15, owned),
      makeList(10, owned),
      makeList(6, owned));
  int32_t len = result != nullptr ? result->length() : -1;
  for (Element *e : owned) {
    delete e;
  }
  return len;
}

} // namespace

static int32_t bench_main(int32_t inner) {
  int32_t iters = inner > 0 ? inner : 1;
  uint32_t total = 0;
  for (int32_t i = 0; i < iters; i++) {
    int32_t len = listOnce();
    if (len != 10) {
      return -1;
    }
    total += static_cast<uint32_t>(len);
  }
  return static_cast<int32_t>(total);
}

TSFG_BENCH_MAIN(bench_main)
