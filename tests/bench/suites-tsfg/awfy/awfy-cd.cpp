// SPDX-License-Identifier: MIT
#include "../../shims/harness-cpp.hpp"

#include <cmath>
#include <cstdint>
#include <memory>
#include <vector>

namespace {

constexpr double MIN_X = 0.0;
constexpr double MIN_Y = 0.0;
constexpr double MAX_X = 1000.0;
constexpr double MAX_Y = 1000.0;
constexpr double MIN_Z = 0.0;
constexpr double MAX_Z = 10.0;
constexpr double PROXIMITY_RADIUS = 1.0;
constexpr double GOOD_VOXEL_SIZE = 2.0;

constexpr int32_t COLOR_RED = 0;
constexpr int32_t COLOR_BLACK = 1;

static int32_t compareF64(double a, double b) {
  if (a == b) return 0;
  if (a < b) return -1;
  if (a > b) return 1;
  if (a == a) return 1;
  return -1;
}

struct Vector2D {
  double x;
  double y;
  Vector2D(double x_, double y_) : x(x_), y(y_) {}
  Vector2D plus(const Vector2D& o) const { return Vector2D(x + o.x, y + o.y); }
  Vector2D minus(const Vector2D& o) const { return Vector2D(x - o.x, y - o.y); }
};

struct Vector3D {
  double x;
  double y;
  double z;
  Vector3D() : x(0.0), y(0.0), z(0.0) {}
  Vector3D(double x_, double y_, double z_) : x(x_), y(y_), z(z_) {}
  Vector3D plus(const Vector3D& o) const { return Vector3D(x + o.x, y + o.y, z + o.z); }
  Vector3D minus(const Vector3D& o) const { return Vector3D(x - o.x, y - o.y, z - o.z); }
  double dot(const Vector3D& o) const { return x * o.x + y * o.y + z * o.z; }
  double squaredMagnitude() const { return dot(*this); }
  double magnitude() const { return std::sqrt(squaredMagnitude()); }
  Vector3D times(double a) const { return Vector3D(x * a, y * a, z * a); }
};

static const Vector2D HORIZONTAL(GOOD_VOXEL_SIZE, 0.0);
static const Vector2D VERTICAL(0.0, GOOD_VOXEL_SIZE);

struct Aircraft {
  int32_t callsign;
  Vector3D position;
  Aircraft(int32_t cs, const Vector3D& pos) : callsign(cs), position(pos) {}
};

struct Collision {
  int32_t aircraftA;
  int32_t aircraftB;
  Vector3D position;
  Collision(int32_t a, int32_t b, const Vector3D& p)
      : aircraftA(a), aircraftB(b), position(p) {}
};

struct Motion {
  int32_t callsign;
  Vector3D posOne;
  Vector3D posTwo;

  Motion(int32_t cs, const Vector3D& p1, const Vector3D& p2)
      : callsign(cs), posOne(p1), posTwo(p2) {}

  Vector3D delta() const { return posTwo.minus(posOne); }

  bool findIntersection(const Motion& other, Vector3D& out) const {
    const Vector3D& init1 = posOne;
    const Vector3D& init2 = other.posOne;
    Vector3D vec1 = delta();
    Vector3D vec2 = other.delta();
    double radius = PROXIMITY_RADIUS;

    double a = vec2.minus(vec1).squaredMagnitude();
    if (a != 0.0) {
      double b = 2.0 * init1.minus(init2).dot(vec1.minus(vec2));
      double c = -radius * radius + init2.minus(init1).squaredMagnitude();
      double discr = b * b - 4.0 * a * c;
      if (discr < 0.0) return false;
      double v1 = (-b - std::sqrt(discr)) / (2.0 * a);
      double v2 = (-b + std::sqrt(discr)) / (2.0 * a);
      if (v1 <= v2 &&
          ((v1 <= 1.0 && 1.0 <= v2) ||
           (v1 <= 0.0 && 0.0 <= v2) ||
           (0.0 <= v1 && v2 <= 1.0))) {
        double v = v1 > 0.0 ? v1 : 0.0;
        Vector3D r1 = init1.plus(vec1.times(v));
        Vector3D r2 = init2.plus(vec2.times(v));
        Vector3D res = r1.plus(r2).times(0.5);
        if (res.x >= MIN_X && res.x <= MAX_X &&
            res.y >= MIN_Y && res.y <= MAX_Y &&
            res.z >= MIN_Z && res.z <= MAX_Z) {
          out = res;
          return true;
        }
      }
      return false;
    }
    double dist = init2.minus(init1).magnitude();
    if (dist <= radius) {
      out = init1.plus(init2).times(0.5);
      return true;
    }
    return false;
  }
};

struct RBNode {
  double kx;
  double ky;
  bool hasVec = false;
  Vector3D valVec;
  std::vector<const Motion*> valMotions;
  bool valBool = false;
  RBNode* left = nullptr;
  RBNode* right = nullptr;
  RBNode* parent = nullptr;
  int32_t color = COLOR_RED;

  RBNode(double x, double y) : kx(x), ky(y) {}

  RBNode* successor() {
    RBNode* x = this;
    if (x->right != nullptr) {
      RBNode* cur = x->right;
      while (cur->left != nullptr) cur = cur->left;
      return cur;
    }
    RBNode* y = x->parent;
    while (y != nullptr && x == y->right) {
      x = y;
      y = y->parent;
    }
    return y;
  }
};

static int32_t compareKey(double ax, double ay, double bx, double by) {
  int32_t c = compareF64(ax, bx);
  return c != 0 ? c : compareF64(ay, by);
}

class RedBlackTree {
 public:
  RBNode* root = nullptr;
  std::vector<std::unique_ptr<RBNode>> arena;

  RBNode* allocNode(double kx, double ky) {
    arena.push_back(std::make_unique<RBNode>(kx, ky));
    return arena.back().get();
  }

  RBNode* findNode(double kx, double ky) const {
    RBNode* cur = root;
    while (cur != nullptr) {
      int32_t cmp = compareKey(kx, ky, cur->kx, cur->ky);
      if (cmp == 0) return cur;
      cur = cmp < 0 ? cur->left : cur->right;
    }
    return nullptr;
  }

  bool hasKey(double kx, double ky) const { return findNode(kx, ky) != nullptr; }

  RBNode* treeInsert(double kx, double ky) {
    RBNode* y = nullptr;
    RBNode* x = root;
    while (x != nullptr) {
      y = x;
      int32_t cmp = compareKey(kx, ky, x->kx, x->ky);
      if (cmp < 0) x = x->left;
      else if (cmp > 0) x = x->right;
      else return x;
    }
    RBNode* z = allocNode(kx, ky);
    z->parent = y;
    if (y == nullptr) {
      root = z;
    } else if (compareKey(kx, ky, y->kx, y->ky) < 0) {
      y->left = z;
    } else {
      y->right = z;
    }
    fixInsert(z);
    return z;
  }

  bool putVec(double kx, double ky, const Vector3D& val, Vector3D& oldOut) {
    RBNode* existing = findNode(kx, ky);
    if (existing != nullptr) {
      bool had = existing->hasVec;
      if (had) oldOut = existing->valVec;
      existing->valVec = val;
      existing->hasVec = true;
      return had;
    }
    RBNode* node = treeInsert(kx, ky);
    node->valVec = val;
    node->hasVec = true;
    return false;
  }

  bool putBool(double kx, double ky, bool val) {
    RBNode* existing = findNode(kx, ky);
    if (existing != nullptr) {
      bool old = existing->valBool;
      existing->valBool = val;
      return old;
    }
    RBNode* node = treeInsert(kx, ky);
    node->valBool = val;
    return false;
  }

  std::vector<const Motion*>& getOrCreateMotions(double kx, double ky) {
    RBNode* existing = findNode(kx, ky);
    if (existing != nullptr) return existing->valMotions;
    return treeInsert(kx, ky)->valMotions;
  }

  void fixInsert(RBNode* x) {
    while (x != root && x->parent != nullptr && x->parent->color == COLOR_RED) {
      RBNode* p = x->parent;
      RBNode* gp = p->parent;
      if (gp == nullptr) break;
      if (p == gp->left) {
        RBNode* y = gp->right;
        if (y != nullptr && y->color == COLOR_RED) {
          p->color = COLOR_BLACK;
          y->color = COLOR_BLACK;
          gp->color = COLOR_RED;
          x = gp;
        } else {
          if (x == p->right) {
            x = p;
            leftRotate(x);
          }
          if (x->parent != nullptr) {
            x->parent->color = COLOR_BLACK;
            if (x->parent->parent != nullptr) {
              x->parent->parent->color = COLOR_RED;
              rightRotate(x->parent->parent);
            }
          }
        }
      } else {
        RBNode* y = gp->left;
        if (y != nullptr && y->color == COLOR_RED) {
          p->color = COLOR_BLACK;
          y->color = COLOR_BLACK;
          gp->color = COLOR_RED;
          x = gp;
        } else {
          if (x == p->left) {
            x = p;
            rightRotate(x);
          }
          if (x->parent != nullptr) {
            x->parent->color = COLOR_BLACK;
            if (x->parent->parent != nullptr) {
              x->parent->parent->color = COLOR_RED;
              leftRotate(x->parent->parent);
            }
          }
        }
      }
    }
    if (root != nullptr) root->color = COLOR_BLACK;
  }

  void remove(double kx, double ky) {
    RBNode* z = findNode(kx, ky);
    if (z == nullptr) return;
    RBNode* y = (z->left != nullptr && z->right != nullptr) ? z->successor() : z;
    RBNode* x = y->left != nullptr ? y->left : y->right;
    RBNode* xParent = y->parent;
    if (x != nullptr) x->parent = y->parent;
    if (y->parent == nullptr) root = x;
    else if (y == y->parent->left) y->parent->left = x;
    else y->parent->right = x;
    if (y != z) {
      if (y->color == COLOR_BLACK) removeFixup(x, xParent);
      y->parent = z->parent;
      y->color = z->color;
      y->left = z->left;
      y->right = z->right;
      if (z->left != nullptr) z->left->parent = y;
      if (z->right != nullptr) z->right->parent = y;
      if (z->parent == nullptr) root = y;
      else if (z == z->parent->left) z->parent->left = y;
      else z->parent->right = y;
    } else if (y->color == COLOR_BLACK) {
      removeFixup(x, xParent);
    }
  }

  void removeFixup(RBNode* x, RBNode* xParent) {
    while (x != root && (x == nullptr || x->color == COLOR_BLACK)) {
      if (xParent == nullptr) break;
      if (x == xParent->left) {
        RBNode* w = xParent->right;
        if (w != nullptr && w->color == COLOR_RED) {
          w->color = COLOR_BLACK;
          xParent->color = COLOR_RED;
          leftRotate(xParent);
          w = xParent->right;
        }
        if (w == nullptr ||
            ((w->left == nullptr || w->left->color == COLOR_BLACK) &&
             (w->right == nullptr || w->right->color == COLOR_BLACK))) {
          if (w != nullptr) w->color = COLOR_RED;
          x = xParent;
          xParent = x->parent;
        } else {
          if (w->right == nullptr || w->right->color == COLOR_BLACK) {
            if (w->left != nullptr) w->left->color = COLOR_BLACK;
            w->color = COLOR_RED;
            rightRotate(w);
            w = xParent->right;
          }
          if (w != nullptr) {
            w->color = xParent->color;
            if (w->right != nullptr) w->right->color = COLOR_BLACK;
          }
          xParent->color = COLOR_BLACK;
          leftRotate(xParent);
          x = root;
          xParent = nullptr;
        }
      } else {
        RBNode* w = xParent->left;
        if (w != nullptr && w->color == COLOR_RED) {
          w->color = COLOR_BLACK;
          xParent->color = COLOR_RED;
          rightRotate(xParent);
          w = xParent->left;
        }
        if (w == nullptr ||
            ((w->right == nullptr || w->right->color == COLOR_BLACK) &&
             (w->left == nullptr || w->left->color == COLOR_BLACK))) {
          if (w != nullptr) w->color = COLOR_RED;
          x = xParent;
          xParent = x->parent;
        } else {
          if (w->left == nullptr || w->left->color == COLOR_BLACK) {
            if (w->right != nullptr) w->right->color = COLOR_BLACK;
            w->color = COLOR_RED;
            leftRotate(w);
            w = xParent->left;
          }
          if (w != nullptr) {
            w->color = xParent->color;
            if (w->left != nullptr) w->left->color = COLOR_BLACK;
          }
          xParent->color = COLOR_BLACK;
          rightRotate(xParent);
          x = root;
          xParent = nullptr;
        }
      }
    }
    if (x != nullptr) x->color = COLOR_BLACK;
  }

  void leftRotate(RBNode* x) {
    RBNode* y = x->right;
    if (y == nullptr) return;
    x->right = y->left;
    if (y->left != nullptr) y->left->parent = x;
    y->parent = x->parent;
    if (x->parent == nullptr) root = y;
    else if (x == x->parent->left) x->parent->left = y;
    else x->parent->right = y;
    y->left = x;
    x->parent = y;
  }

  void rightRotate(RBNode* y) {
    RBNode* x = y->left;
    if (x == nullptr) return;
    y->left = x->right;
    if (x->right != nullptr) x->right->parent = y;
    x->parent = y->parent;
    if (y->parent == nullptr) root = x;
    else if (y == y->parent->left) y->parent->left = x;
    else y->parent->right = x;
    x->right = y;
    y->parent = x;
  }

  void collectMissingKeys(const RedBlackTree& seen, std::vector<double>& out) const {
    if (root == nullptr) return;
    RBNode* cur = root;
    while (cur->left != nullptr) cur = cur->left;
    while (cur != nullptr) {
      if (!seen.hasKey(cur->kx, cur->ky)) out.push_back(cur->kx);
      cur = cur->successor();
    }
  }

  void collectMultiMotions(std::vector<std::vector<const Motion*>*>& out) const {
    if (root == nullptr) return;
    RBNode* cur = root;
    while (cur->left != nullptr) cur = cur->left;
    while (cur != nullptr) {
      if (cur->valMotions.size() > 1) out.push_back(&cur->valMotions);
      cur = cur->successor();
    }
  }
};

static bool isInVoxel(const Vector2D& voxel, const Motion& motion) {
  if (voxel.x > MAX_X || voxel.x + GOOD_VOXEL_SIZE <= MIN_X ||
      voxel.y > MAX_Y || voxel.y + GOOD_VOXEL_SIZE <= MIN_Y) {
    return false;
  }
  const Vector3D& init = motion.posOne;
  const Vector3D& fin = motion.posTwo;
  double vS = GOOD_VOXEL_SIZE;
  double r = PROXIMITY_RADIUS / 2.0;
  double vX = voxel.x;
  double x0 = init.x;
  double xv = fin.x - init.x;
  double vY = voxel.y;
  double y0 = init.y;
  double yv = fin.y - init.y;

  double lowX = (vX - r - x0) / xv;
  double highX = (vX + vS + r - x0) / xv;
  if (xv < 0.0) { double t = lowX; lowX = highX; highX = t; }

  double lowY = (vY - r - y0) / yv;
  double highY = (vY + vS + r - y0) / yv;
  if (yv < 0.0) { double t = lowY; lowY = highY; highY = t; }

  bool okX = (xv == 0.0 && vX <= x0 + r && x0 - r <= vX + vS) ||
             (lowX <= 1.0 && 1.0 <= highX) ||
             (lowX <= 0.0 && 0.0 <= highX) ||
             (0.0 <= lowX && highX <= 1.0);
  bool okY = (yv == 0.0 && vY <= y0 + r && y0 - r <= vY + vS) ||
             (lowY <= 1.0 && 1.0 <= highY) ||
             (lowY <= 0.0 && 0.0 <= highY) ||
             (0.0 <= lowY && highY <= 1.0);
  bool okXY = (xv == 0.0 || yv == 0.0 ||
               (lowY <= highX && highX <= highY) ||
               (lowY <= lowX && lowX <= highY) ||
               (lowX <= lowY && highY <= highX));
  return okX && okY && okXY;
}

static void recurseVoxel(RedBlackTree& voxelMap, RedBlackTree& seen,
                         const Vector2D& nextVoxel, const Motion* motion) {
  if (!isInVoxel(nextVoxel, *motion)) return;
  if (seen.putBool(nextVoxel.x, nextVoxel.y, true)) return;
  voxelMap.getOrCreateMotions(nextVoxel.x, nextVoxel.y).push_back(motion);
  recurseVoxel(voxelMap, seen, nextVoxel.minus(HORIZONTAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.plus(HORIZONTAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.minus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.plus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.minus(HORIZONTAL).minus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.minus(HORIZONTAL).plus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.plus(HORIZONTAL).minus(VERTICAL), motion);
  recurseVoxel(voxelMap, seen, nextVoxel.plus(HORIZONTAL).plus(VERTICAL), motion);
}

static Vector2D voxelHash(const Vector3D& pos) {
  int32_t xDiv = static_cast<int32_t>(pos.x / GOOD_VOXEL_SIZE);
  double x = GOOD_VOXEL_SIZE * static_cast<double>(xDiv);
  if (pos.x < 0.0) x -= GOOD_VOXEL_SIZE;
  int32_t yDiv = static_cast<int32_t>(pos.y / GOOD_VOXEL_SIZE);
  double y = GOOD_VOXEL_SIZE * static_cast<double>(yDiv);
  if (pos.y < 0.0) y -= GOOD_VOXEL_SIZE;
  return Vector2D(x, y);
}

class CollisionDetector {
 public:
  RedBlackTree state;

  int32_t handleNewFrame(const std::vector<Aircraft>& frame) {
    std::vector<Motion> motions;
    motions.reserve(frame.size());
    RedBlackTree seen;
    for (const Aircraft& ac : frame) {
      double key = static_cast<double>(ac.callsign);
      Vector3D oldPos;
      bool hadOld = state.putVec(key, 0.0, ac.position, oldPos);
      seen.putBool(key, 0.0, true);
      if (!hadOld) oldPos = ac.position;
      motions.emplace_back(ac.callsign, oldPos, ac.position);
    }
    std::vector<double> toRemove;
    state.collectMissingKeys(seen, toRemove);
    for (double k : toRemove) state.remove(k, 0.0);

    RedBlackTree voxelMap;
    for (const Motion& m : motions) {
      RedBlackTree vSeen;
      recurseVoxel(voxelMap, vSeen, voxelHash(m.posOne), &m);
    }
    std::vector<std::vector<const Motion*>*> allReduced;
    voxelMap.collectMultiMotions(allReduced);

    std::vector<Collision> collisions;
    for (auto* reduced : allReduced) {
      size_t mLen = reduced->size();
      for (size_t i = 0; i < mLen; ++i) {
        const Motion* m1 = (*reduced)[i];
        for (size_t j = i + 1; j < mLen; ++j) {
          const Motion* m2 = (*reduced)[j];
          Vector3D pos;
          if (m1->findIntersection(*m2, pos)) {
            collisions.emplace_back(m1->callsign, m2->callsign, pos);
          }
        }
      }
    }
    return static_cast<int32_t>(collisions.size());
  }
};

static bool verifyCollisions(int32_t actualCollisions, int32_t numAircrafts) {
  if (numAircrafts == 1000) return actualCollisions == 14484;
  if (numAircrafts == 500) return actualCollisions == 14484;
  if (numAircrafts == 250) return actualCollisions == 10830;
  if (numAircrafts == 200) return actualCollisions == 8655;
  if (numAircrafts == 100) return actualCollisions == 4305;
  if (numAircrafts == 10) return actualCollisions == 390;
  if (numAircrafts == 2) return actualCollisions == 42;
  return actualCollisions >= 0;
}

}  // namespace

static int32_t bench_main(int32_t inner) {
  int32_t numAircrafts = inner < 2 ? 2 : inner;
  if ((numAircrafts & 1) != 0) numAircrafts += 1;
  CollisionDetector detector;
  int32_t actualCollisions = 0;
  for (int32_t i = 0; i < 200; ++i) {
    double time = static_cast<double>(i) / 10.0;
    std::vector<Aircraft> frame;
    frame.reserve(static_cast<size_t>(numAircrafts));
    for (int32_t j = 0; j < numAircrafts; j += 2) {
      double fj = static_cast<double>(j) * 3.0;
      frame.emplace_back(j, Vector3D(time, std::cos(time) * 2.0 + fj, 10.0));
      frame.emplace_back(j + 1, Vector3D(time, std::sin(time) * 2.0 + fj, 10.0));
    }
    actualCollisions += detector.handleNewFrame(frame);
  }
  if (!verifyCollisions(actualCollisions, numAircrafts)) return -1;
  return actualCollisions;
}

TSFG_BENCH_MAIN(bench_main)
