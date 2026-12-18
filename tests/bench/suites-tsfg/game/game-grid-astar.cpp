// SPDX-License-Identifier: MIT
#include <cstdint>
#include <vector>
#include "../../shims/harness-cpp.hpp"

namespace {

constexpr int32_t GRID_W = 128;
constexpr int32_t GRID_H = 128;
constexpr int32_t GRID_N = 16384;
constexpr int32_t INF_COST = 1000000000;

struct AstarBuffers {
  std::vector<int32_t> terrain;
  std::vector<int32_t> g_score;
  std::vector<int32_t> g_stamp;
  std::vector<int32_t> closed_stamp;
  std::vector<int32_t> heap_key;
  std::vector<int32_t> heap_node;

  AstarBuffers()
      : terrain(GRID_N, 10),
        g_score(GRID_N, INF_COST),
        g_stamp(GRID_N, 0),
        closed_stamp(GRID_N, 0),
        heap_key(GRID_N, 0),
        heap_node(GRID_N, 0) {}
};

AstarBuffers g_astar;

static inline int32_t abs_i32(int32_t v) {
  return v < 0 ? -v : v;
}

static void build_obstacle_map(int32_t* terrain) {
  for (int32_t y = 0; y < GRID_H; ++y) {
    for (int32_t x = 0; x < GRID_W; ++x) {
      const int32_t idx = (y << 7) | x;
      int32_t cost = 10;
      const uint32_t h = (static_cast<uint32_t>(idx + 17) * 1664525u) ^
                         (static_cast<uint32_t>(y + 31) * 2246822519u);
      const uint32_t r = (h >> 16) & 31u;
      if (r < 6u) {
        cost = 0;
      } else if (r < 12u) {
        cost = 15;
      } else if (r < 16u) {
        cost = 20;
      }
      if ((x == 32 || x == 64 || x == 96) && (y & 15) != 7 && (y & 15) != 8) {
        cost = 0;
      }
      if ((y == 40 || y == 88) && (x & 15) != 5 && (x & 15) != 6) {
        cost = 0;
      }
      if (x == 0 || y == 0 || x == GRID_W - 1 || y == GRID_H - 1) {
        cost = 10;
      }
      terrain[idx] = cost;
    }
  }
}

static int32_t astar_query(
    const int32_t* terrain,
    int32_t* g_score,
    int32_t* g_stamp,
    int32_t* closed_stamp,
    int32_t* heap_key,
    int32_t* heap_node,
    int32_t sx,
    int32_t sy,
    int32_t gx,
    int32_t gy,
    int32_t stamp) {
  const int32_t start_idx = (sy << 7) | sx;
  const int32_t goal_idx = (gy << 7) | gx;
  if (start_idx == goal_idx) {
    return 0;
  }

  const int32_t start_h = (abs_i32(sx - gx) + abs_i32(sy - gy)) * 10;
  g_stamp[start_idx] = stamp;
  g_score[start_idx] = 0;
  heap_key[0] = (start_h << 14) | start_idx;
  heap_node[0] = start_idx;
  int32_t heap_size = 1;

  int32_t expanded = 0;
  int32_t found_cost = -1;

  while (heap_size > 0) {
    const int32_t cur = heap_node[0];
    heap_size -= 1;
    if (heap_size > 0) {
      const int32_t last_key = heap_key[heap_size];
      const int32_t last_node = heap_node[heap_size];
      int32_t pos = 0;
      while (true) {
        const int32_t left = (pos << 1) + 1;
        if (left >= heap_size) break;
        int32_t smallest = left;
        const int32_t right = left + 1;
        if (right < heap_size && heap_key[right] < heap_key[left]) {
          smallest = right;
        }
        if (heap_key[smallest] >= last_key) break;
        heap_key[pos] = heap_key[smallest];
        heap_node[pos] = heap_node[smallest];
        pos = smallest;
      }
      heap_key[pos] = last_key;
      heap_node[pos] = last_node;
    }

    if (closed_stamp[cur] == stamp) {
      continue;
    }
    closed_stamp[cur] = stamp;
    expanded += 1;

    if (cur == goal_idx) {
      found_cost = g_score[cur];
      break;
    }

    const int32_t cur_g = g_score[cur];
    const int32_t cx = cur & 127;
    const int32_t cy = cur >> 7;

    for (int32_t dir = 0; dir < 4; ++dir) {
      int32_t nx = cx;
      int32_t ny = cy;
      if (dir == 0) nx = cx + 1;
      else if (dir == 1) nx = cx - 1;
      else if (dir == 2) ny = cy + 1;
      else ny = cy - 1;

      if (nx < 0 || nx >= GRID_W || ny < 0 || ny >= GRID_H) {
        continue;
      }
      const int32_t n_idx = (ny << 7) | nx;
      const int32_t step_cost = terrain[n_idx];
      if (step_cost == 0 || closed_stamp[n_idx] == stamp) {
        continue;
      }

      const int32_t ng = cur_g + step_cost;
      const int32_t prev_g = (g_stamp[n_idx] == stamp) ? g_score[n_idx] : INF_COST;
      if (ng < prev_g) {
        g_stamp[n_idx] = stamp;
        g_score[n_idx] = ng;
        const int32_t h_cost = (abs_i32(nx - gx) + abs_i32(ny - gy)) * 10;
        const int32_t f_key = ((ng + h_cost) << 14) | n_idx;

        int32_t pos = heap_size;
        heap_size += 1;
        while (pos > 0) {
          const int32_t parent = (pos - 1) >> 1;
          if (heap_key[parent] <= f_key) break;
          heap_key[pos] = heap_key[parent];
          heap_node[pos] = heap_node[parent];
          pos = parent;
        }
        heap_key[pos] = f_key;
        heap_node[pos] = n_idx;
      }
    }
  }

  return static_cast<int32_t>((static_cast<uint32_t>(found_cost) * 131u) ^
                              static_cast<uint32_t>(expanded));
}

static int32_t bench_main(int32_t inner) {
  const int32_t queries = inner > 0 ? inner : 1;
  build_obstacle_map(g_astar.terrain.data());
  for (int32_t i = 0; i < GRID_N; ++i) {
    g_astar.g_stamp[i] = 0;
    g_astar.closed_stamp[i] = 0;
  }

  uint32_t hash = 2166136261u;
  for (int32_t q = 0; q < queries; ++q) {
    const int32_t sx = 2 + ((q * 19) & 63);
    const int32_t sy = 2 + ((q * 29) & 63);
    const int32_t gx = 64 + ((q * 23 + 11) & 61);
    const int32_t gy = 64 + ((q * 37 + 7) & 61);
    const int32_t open_s = g_astar.terrain[(sy << 7) | sx] != 0 ? sx : 0;
    const int32_t open_g = g_astar.terrain[(gy << 7) | gx] != 0 ? gx : 127;
    const int32_t res = astar_query(
        g_astar.terrain.data(),
        g_astar.g_score.data(),
        g_astar.g_stamp.data(),
        g_astar.closed_stamp.data(),
        g_astar.heap_key.data(),
        g_astar.heap_node.data(),
        open_s,
        sy,
        open_g,
        gy,
        q + 1);
    hash = (hash ^ static_cast<uint32_t>(res)) * 16777619u;
  }
  return static_cast<int32_t>(hash);
}

}  // namespace

TSFG_BENCH_MAIN(bench_main)
