// SPDX-License-Identifier: MIT
// Standalone C++20 Host Threadpool & Custom Allocator Delegation Test Harness (Phase 4 S7).
// Build example (Linux):
//   g++ -std=c++20 -O2 -Wall -Wextra -pthread -Iinclude tests/ecs/s7-host-job-delegation.cpp <libtsfg_runtime.a> -o s7-host-job-delegation

#include "tsfg_runtime.h"

#include <atomic>
#include <cassert>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>

#if defined(_WIN32)
#include <malloc.h>
#endif

static_assert(sizeof(void*) != 8 || sizeof(TsfgAllocatorDesc) == 40, "TsfgAllocatorDesc must be 40 bytes on 64-bit");
static_assert(sizeof(void*) != 8 || offsetof(TsfgAllocatorDesc, struct_size) == 0, "TsfgAllocatorDesc.struct_size");
static_assert(sizeof(void*) != 8 || offsetof(TsfgAllocatorDesc, user_data) == 8, "TsfgAllocatorDesc.user_data");
static_assert(sizeof(void*) != 8 || offsetof(TsfgAllocatorDesc, alloc) == 16, "TsfgAllocatorDesc.alloc");
static_assert(sizeof(void*) != 8 || offsetof(TsfgAllocatorDesc, realloc) == 24, "TsfgAllocatorDesc.realloc");
static_assert(sizeof(void*) != 8 || offsetof(TsfgAllocatorDesc, free) == 32, "TsfgAllocatorDesc.free");

static_assert(sizeof(void*) != 8 || sizeof(TsfgJobDispatcherDesc) == 24, "TsfgJobDispatcherDesc must be 24 bytes on 64-bit");
static_assert(sizeof(void*) != 8 || offsetof(TsfgJobDispatcherDesc, struct_size) == 0, "TsfgJobDispatcherDesc.struct_size");
static_assert(sizeof(void*) != 8 || offsetof(TsfgJobDispatcherDesc, max_worker_slots) == 4, "TsfgJobDispatcherDesc.max_worker_slots");
static_assert(sizeof(void*) != 8 || offsetof(TsfgJobDispatcherDesc, host_user_data) == 8, "TsfgJobDispatcherDesc.host_user_data");
static_assert(sizeof(void*) != 8 || offsetof(TsfgJobDispatcherDesc, dispatch_and_wait) == 16, "TsfgJobDispatcherDesc.dispatch_and_wait");

static_assert(sizeof(void*) != 8 || sizeof(TsfgEcsChunkView) == 56, "TsfgEcsChunkView must be 56 bytes on 64-bit");
static_assert(sizeof(void*) != 8 || offsetof(TsfgEcsChunkView, chunk_id) == 0, "TsfgEcsChunkView.chunk_id");
static_assert(sizeof(void*) != 8 || offsetof(TsfgEcsChunkView, row_count) == 8, "TsfgEcsChunkView.row_count");
static_assert(sizeof(void*) != 8 || offsetof(TsfgEcsChunkView, worker_slot) == 12, "TsfgEcsChunkView.worker_slot");
static_assert(sizeof(void*) != 8 || offsetof(TsfgEcsChunkView, entities) == 24, "TsfgEcsChunkView.entities");
static_assert(sizeof(void*) != 8 || offsetof(TsfgEcsChunkView, comp_data) == 32, "TsfgEcsChunkView.comp_data");
static_assert(sizeof(void*) != 8 || offsetof(TsfgEcsChunkView, comp_strides) == 40, "TsfgEcsChunkView.comp_strides");
static_assert(sizeof(void*) != 8 || offsetof(TsfgEcsChunkView, cmd_queue) == 48, "TsfgEcsChunkView.cmd_queue");

namespace {

void* alignedAllocRaw(size_t size, size_t alignment) {
    const size_t eff_size = size == 0 ? 1 : size;
    const size_t eff_align = alignment < sizeof(void*) ? sizeof(void*) : alignment;
#if defined(_WIN32)
    return _aligned_malloc(eff_size, eff_align);
#else
    void* ptr = nullptr;
    if (posix_memalign(&ptr, eff_align, eff_size) != 0) {
        return nullptr;
    }
    return ptr;
#endif
}

void alignedFreeRaw(void* ptr) {
    if (!ptr) return;
#if defined(_WIN32)
    _aligned_free(ptr);
#else
    std::free(ptr);
#endif
}

struct TrackingHostAllocator {
    std::atomic<uint64_t> alloc_calls{0};
    std::atomic<uint64_t> realloc_calls{0};
    std::atomic<uint64_t> free_calls{0};
    std::atomic<int64_t> live_allocs{0};
    std::atomic<int64_t> live_bytes{0};
    std::atomic<int64_t> peak_bytes{0};

    void updatePeak(int64_t cur) {
        int64_t prev = peak_bytes.load(std::memory_order_relaxed);
        while (cur > prev && !peak_bytes.compare_exchange_weak(prev, cur, std::memory_order_acq_rel)) {
        }
    }

    static void* allocCb(void* ud, size_t size, size_t alignment) {
        auto* self = static_cast<TrackingHostAllocator*>(ud);
        void* p = alignedAllocRaw(size, alignment);
        if (!p) return nullptr;
        self->alloc_calls.fetch_add(1, std::memory_order_acq_rel);
        self->live_allocs.fetch_add(1, std::memory_order_acq_rel);
        const int64_t now = self->live_bytes.fetch_add(static_cast<int64_t>(size), std::memory_order_acq_rel) +
                            static_cast<int64_t>(size);
        self->updatePeak(now);
        return p;
    }

    static void* reallocCb(void* ud, void* ptr, size_t old_size, size_t new_size, size_t alignment) {
        auto* self = static_cast<TrackingHostAllocator*>(ud);
        if (!ptr) return allocCb(ud, new_size, alignment);
        void* next = alignedAllocRaw(new_size, alignment);
        if (!next) return nullptr;
        const size_t copy_n = old_size < new_size ? old_size : new_size;
        if (copy_n > 0) std::memcpy(next, ptr, copy_n);
        alignedFreeRaw(ptr);
        self->realloc_calls.fetch_add(1, std::memory_order_acq_rel);
        const int64_t delta = static_cast<int64_t>(new_size) - static_cast<int64_t>(old_size);
        const int64_t now = self->live_bytes.fetch_add(delta, std::memory_order_acq_rel) + delta;
        self->updatePeak(now);
        return next;
    }

    static void freeCb(void* ud, void* ptr, size_t size, size_t /*alignment*/) {
        if (!ptr) return;
        auto* self = static_cast<TrackingHostAllocator*>(ud);
        alignedFreeRaw(ptr);
        self->free_calls.fetch_add(1, std::memory_order_acq_rel);
        self->live_allocs.fetch_sub(1, std::memory_order_acq_rel);
        self->live_bytes.fetch_sub(static_cast<int64_t>(size), std::memory_order_acq_rel);
    }

    TsfgAllocatorDesc desc() {
        TsfgAllocatorDesc d{};
        d.struct_size = static_cast<uint32_t>(sizeof(TsfgAllocatorDesc));
        d.reserved = 0;
        d.user_data = this;
        d.alloc = &TrackingHostAllocator::allocCb;
        d.realloc = &TrackingHostAllocator::reallocCb;
        d.free = &TrackingHostAllocator::freeCb;
        return d;
    }
};

// Persistent 8-thread out-of-order C++20 work pool simulating a commercial game engine job system.
class OutOfOrderHostPool {
public:
    explicit OutOfOrderHostPool(uint32_t worker_count) : worker_slots_(worker_count) {
        threads_.reserve(worker_slots_);
        for (uint32_t slot = 0; slot < worker_slots_; ++slot) {
            threads_.emplace_back([this, slot]() { workerLoop(slot); });
        }
    }

    ~OutOfOrderHostPool() {
        {
            std::lock_guard<std::mutex> lk(mu_);
            stop_ = true;
            ++epoch_;
        }
        cv_work_.notify_all();
        for (auto& th : threads_) {
            if (th.joinable()) th.join();
        }
    }

    TsfgJobDispatcherDesc desc() {
        TsfgJobDispatcherDesc d{};
        d.struct_size = static_cast<uint32_t>(sizeof(TsfgJobDispatcherDesc));
        d.max_worker_slots = worker_slots_;
        d.host_user_data = this;
        d.dispatch_and_wait = &OutOfOrderHostPool::dispatchAndWait;
        return d;
    }

    uint64_t dispatchCount() const { return dispatch_count_.load(std::memory_order_acquire); }

private:
    static void dispatchAndWait(
        void* host_user_data,
        uint32_t batch_count,
        TsfgParallelRangeFn range_fn,
        void* task_ctx
    ) {
        auto* self = static_cast<OutOfOrderHostPool*>(host_user_data);
        self->dispatch_count_.fetch_add(1, std::memory_order_acq_rel);
        if (batch_count == 0) return;

        {
            std::lock_guard<std::mutex> lk(self->mu_);
            self->cur_batch_count_ = batch_count;
            self->cur_range_fn_ = range_fn;
            self->cur_task_ctx_ = task_ctx;
            self->next_seq_.store(0, std::memory_order_release);
            self->active_workers_.store(self->worker_slots_, std::memory_order_release);
            ++self->epoch_;
        }
        self->cv_work_.notify_all();

        std::unique_lock<std::mutex> lk(self->mu_);
        self->cv_done_.wait(lk, [self]() { return self->active_workers_.load(std::memory_order_acquire) == 0; });
    }

    void workerLoop(uint32_t slot) {
        uint64_t seen_epoch = 0;
        while (true) {
            uint32_t batch_count = 0;
            TsfgParallelRangeFn range_fn = nullptr;
            void* task_ctx = nullptr;
            {
                std::unique_lock<std::mutex> lk(mu_);
                cv_work_.wait(lk, [&]() { return epoch_ != seen_epoch; });
                if (stop_) return;
                seen_epoch = epoch_;
                batch_count = cur_batch_count_;
                range_fn = cur_range_fn_;
                task_ctx = cur_task_ctx_;
            }

            while (true) {
                const uint32_t seq = next_seq_.fetch_add(1, std::memory_order_acq_rel);
                if (seq >= batch_count) break;
                // Deliberately execute batches in reversed/scrambled order across threads.
                const uint32_t batch_index = batch_count - 1u - seq;
                range_fn(task_ctx, batch_index, slot);
            }

            if (active_workers_.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                std::lock_guard<std::mutex> lk(mu_);
                cv_done_.notify_one();
            }
        }
    }

    uint32_t worker_slots_;
    std::vector<std::thread> threads_;
    std::mutex mu_;
    std::condition_variable cv_work_;
    std::condition_variable cv_done_;
    bool stop_{false};
    uint64_t epoch_{0};
    uint32_t cur_batch_count_{0};
    TsfgParallelRangeFn cur_range_fn_{nullptr};
    void* cur_task_ctx_{nullptr};
    std::atomic<uint32_t> next_seq_{0};
    std::atomic<uint32_t> active_workers_{0};
    std::atomic<uint64_t> dispatch_count_{0};
};

struct Pos {
    float x;
    float y;
};

struct Vel {
    float vx;
    float vy;
};

struct Life {
    int32_t ttl;
};

struct SimEnv {
    uint32_t pos_id;
    uint32_t vel_id;
    uint32_t life_id;
    uint32_t frame;
    std::atomic<uint32_t> scratch_errors{0};
};

int32_t simChunkKernel(TsfgEngineHandle eng, const TsfgEcsChunkView* chunk, void* user_ctx) {
    auto* env = static_cast<SimEnv*>(user_ctx);
    const TsfgArenaMark mark = tsfg_rt_arena_mark(eng);
    const TsfgScratchSpan tmp_x = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_F32, chunk->row_count, 1);
    if (tmp_x.born_gen == 0) {
        env->scratch_errors.fetch_add(1, std::memory_order_acq_rel);
        return -1;
    }

    auto* pos = reinterpret_cast<Pos*>(chunk->comp_data[0]);
    const auto* vel = reinterpret_cast<const Vel*>(chunk->comp_data[1]);
    auto* life = reinterpret_cast<Life*>(chunk->comp_data[2]);

    uint32_t local_seq = 0;
    const uint32_t comp_ids[3] = {env->pos_id, env->vel_id, env->life_id};
    const size_t comp_lens[3] = {sizeof(Pos), sizeof(Vel), sizeof(Life)};

    for (uint32_t r = 0; r < chunk->row_count; ++r) {
        const float nx = pos[r].x + vel[r].vx * 0.125f;
        const float ny = pos[r].y + vel[r].vy * 0.125f;

        uint32_t nx_bits = 0;
        std::memcpy(&nx_bits, &nx, sizeof(nx_bits));
        TsfgVal v{};
        v.tag = TSFG_TAG_F32;
        v.payload = nx_bits;
        tsfg_rt_arena_span_set(eng, tmp_x, r, v);
        const TsfgVal roundtrip = tsfg_rt_arena_span_get(eng, tmp_x, r);
        uint32_t rt_bits = static_cast<uint32_t>(roundtrip.payload);
        float rx = 0.0f;
        std::memcpy(&rx, &rt_bits, sizeof(rx));

        pos[r].x = rx;
        pos[r].y = ny;
        life[r].ttl -= 1;

        if (life[r].ttl <= 0) {
            const TsfgResourceHandle e = chunk->entities[r];
            if (tsfg_ecs_cmd_despawn(chunk->cmd_queue, chunk->worker_slot, 0, chunk->chunk_id, r, local_seq++, e) != 0) {
                return -2;
            }
            Pos np{rx * 0.5f, ny * 0.5f};
            Vel nv{-vel[r].vx, vel[r].vy + 0.25f};
            Life nl{static_cast<int32_t>(40u + ((e.index + env->frame) % 60u))};
            const uint8_t* payloads[3] = {
                reinterpret_cast<const uint8_t*>(&np),
                reinterpret_cast<const uint8_t*>(&nv),
                reinterpret_cast<const uint8_t*>(&nl),
            };
            TsfgResourceHandle placeholder{};
            if (tsfg_ecs_cmd_spawn(
                    chunk->cmd_queue,
                    chunk->worker_slot,
                    0,
                    chunk->chunk_id,
                    r,
                    local_seq++,
                    comp_ids,
                    payloads,
                    comp_lens,
                    3,
                    &placeholder) != 0) {
                return -3;
            }
            if ((e.index & 15u) == 0u) {
                if (tsfg_ecs_cmd_despawn(chunk->cmd_queue, chunk->worker_slot, 0, chunk->chunk_id, r, local_seq++, e) != 0) {
                    return -4;
                }
            }
        }
    }

    if (tsfg_rt_arena_rewind(eng, mark) != 0) {
        env->scratch_errors.fetch_add(1, std::memory_order_acq_rel);
        return -5;
    }
    return 0;
}

struct SimResult {
    uint8_t digest[32]{};
    size_t live_count{0};
    uint64_t replayed{0};
    uint64_t spawned{0};
    uint64_t despawned{0};
    uint64_t rejected_stale{0};
    uint32_t scratch_errors{0};
};

SimResult runSimulation100k60Frames(
    uint32_t internal_workers,
    const TsfgAllocatorDesc* alloc_desc,
    const TsfgJobDispatcherDesc* job_desc
) {
    TsfgEngineHandle eng = tsfg_engine_create_with_allocator(
        8u * 1024u * 1024u,
        64u * 1024u,
        internal_workers,
        alloc_desc
    );
    if (!eng) {
        std::fprintf(stderr, "FAIL: tsfg_engine_create_with_allocator returned NULL\n");
        std::exit(1);
    }

    if (job_desc) {
        const int32_t rc = tsfg_engine_set_job_dispatcher(eng, job_desc);
        if (rc != 0) {
            std::fprintf(stderr, "FAIL: tsfg_engine_set_job_dispatcher failed (%d)\n", rc);
            std::exit(2);
        }
    }

    const int32_t pid = tsfg_ecs_register_component(eng, "Pos", sizeof(Pos), alignof(Pos));
    const int32_t vid = tsfg_ecs_register_component(eng, "Vel", sizeof(Vel), alignof(Vel));
    const int32_t lid = tsfg_ecs_register_component(eng, "Life", sizeof(Life), alignof(Life));
    if (pid < 0 || vid < 0 || lid < 0) {
        std::fprintf(stderr, "FAIL: component registration failed\n");
        std::exit(3);
    }

    const uint64_t mask = (uint64_t{1} << pid) | (uint64_t{1} << vid) | (uint64_t{1} << lid);
    constexpr uint32_t kEntityCount = 100000u;
    for (uint32_t i = 0; i < kEntityCount; ++i) {
        TsfgResourceHandle h{};
        if (tsfg_ecs_spawn(eng, mask, &h) != 0) {
            std::fprintf(stderr, "FAIL: spawn entity %u\n", i);
            std::exit(4);
        }
        const float fi = static_cast<float>(i % 1024u);
        Pos p{fi * 0.25f, -fi * 0.125f};
        Vel v{static_cast<float>(static_cast<int32_t>(i % 7u) - 3), static_cast<float>(static_cast<int32_t>(i % 5u) - 2)};
        Life l{static_cast<int32_t>(10u + (i % 120u))};
        if (tsfg_ecs_set_component_bytes(eng, h, static_cast<uint32_t>(pid), reinterpret_cast<const uint8_t*>(&p), sizeof(p)) != 0 ||
            tsfg_ecs_set_component_bytes(eng, h, static_cast<uint32_t>(vid), reinterpret_cast<const uint8_t*>(&v), sizeof(v)) != 0 ||
            tsfg_ecs_set_component_bytes(eng, h, static_cast<uint32_t>(lid), reinterpret_cast<const uint8_t*>(&l), sizeof(l)) != 0) {
            std::fprintf(stderr, "FAIL: set component bytes %u\n", i);
            std::exit(5);
        }
    }

    SimEnv env{
        static_cast<uint32_t>(pid),
        static_cast<uint32_t>(vid),
        static_cast<uint32_t>(lid),
        0u,
    };
    const uint32_t cids[3] = {env.pos_id, env.vel_id, env.life_id};
    const uint8_t writes[3] = {1u, 0u, 1u};

    SimResult out{};
    for (uint32_t frame = 0; frame < 60u; ++frame) {
        env.frame = frame;
        TsfgEcsCmdReplayStats stats{};
        const int32_t rc = tsfg_ecs_dispatch_chunk_wave(
            eng,
            0u,
            cids,
            writes,
            3u,
            &simChunkKernel,
            &env,
            &stats
        );
        if (rc != 0) {
            std::fprintf(stderr, "FAIL: tsfg_ecs_dispatch_chunk_wave frame %u returned %d\n", frame, rc);
            std::exit(6);
        }
        out.replayed += stats.replayed;
        out.spawned += stats.spawned;
        out.despawned += stats.despawned;
        out.rejected_stale += stats.rejected_stale;
    }

    out.live_count = tsfg_ecs_live_count(eng);
    out.scratch_errors = env.scratch_errors.load(std::memory_order_acquire);
    if (tsfg_ecs_world_digest(eng, out.digest) != 0) {
        std::fprintf(stderr, "FAIL: tsfg_ecs_world_digest failed\n");
        std::exit(7);
    }

    tsfg_engine_destroy(eng);
    return out;
}

void formatHex(const uint8_t digest[32], char out_hex[65]) {
    static constexpr char kHex[] = "0123456789abcdef";
    for (int i = 0; i < 32; ++i) {
        out_hex[i * 2] = kHex[digest[i] >> 4];
        out_hex[i * 2 + 1] = kHex[digest[i] & 0x0f];
    }
    out_hex[64] = '\0';
}

void verifyValidationErrors() {
    TrackingHostAllocator alloc{};
    TsfgAllocatorDesc bad_alloc = alloc.desc();
    bad_alloc.struct_size = 4;
    if (tsfg_engine_create_with_allocator(1024 * 1024, 16384, 1, &bad_alloc) != nullptr) {
        std::fprintf(stderr, "FAIL: expected bad allocator struct_size to fail\n");
        std::exit(10);
    }
    bad_alloc = alloc.desc();
    bad_alloc.free = nullptr;
    if (tsfg_engine_create_with_allocator(1024 * 1024, 16384, 1, &bad_alloc) != nullptr) {
        std::fprintf(stderr, "FAIL: expected null free callback to fail\n");
        std::exit(11);
    }

    TsfgEngineHandle eng = tsfg_engine_create(1024 * 1024, 16384, 2);
    if (!eng) std::exit(12);

    OutOfOrderHostPool pool(4);
    TsfgJobDispatcherDesc bad = pool.desc();
    bad.max_worker_slots = 0;
    if (tsfg_engine_set_job_dispatcher(eng, &bad) != -2) std::exit(13);

    bad = pool.desc();
    bad.max_worker_slots = 257;
    if (tsfg_engine_set_job_dispatcher(eng, &bad) != -2) std::exit(14);

    bad = pool.desc();
    bad.dispatch_and_wait = nullptr;
    if (tsfg_engine_set_job_dispatcher(eng, &bad) != -2) std::exit(15);

    if (tsfg_engine_set_job_dispatcher(nullptr, &bad) != -1) std::exit(16);

    TsfgJobDispatcherDesc ok = pool.desc();
    if (tsfg_engine_set_job_dispatcher(eng, &ok) != 0) std::exit(17);
    if (tsfg_engine_set_job_dispatcher(eng, nullptr) != 0) std::exit(18);
    tsfg_engine_destroy(eng);
}

} // namespace

int main() {
    verifyValidationErrors();

    const SimResult r1 = runSimulation100k60Frames(1u, nullptr, nullptr);
    const SimResult r4 = runSimulation100k60Frames(4u, nullptr, nullptr);
    const SimResult r8 = runSimulation100k60Frames(8u, nullptr, nullptr);

    TrackingHostAllocator tracker{};
    const TsfgAllocatorDesc alloc_desc = tracker.desc();
    OutOfOrderHostPool host_pool(8u);
    const TsfgJobDispatcherDesc job_desc = host_pool.desc();
    const SimResult r_host = runSimulation100k60Frames(1u, &alloc_desc, &job_desc);

    if (r1.scratch_errors != 0 || r4.scratch_errors != 0 || r8.scratch_errors != 0 || r_host.scratch_errors != 0) {
        std::fprintf(stderr, "FAIL: scratch arena errors detected\n");
        return 20;
    }
    if (r1.live_count != r4.live_count || r1.live_count != r8.live_count || r1.live_count != r_host.live_count) {
        std::fprintf(stderr, "FAIL: live_count mismatch\n");
        return 21;
    }
    if (r1.replayed != r4.replayed || r1.replayed != r8.replayed || r1.replayed != r_host.replayed || r1.replayed < 50000) {
        std::fprintf(stderr, "FAIL: replayed command count mismatch (%llu vs %llu)\n",
            static_cast<unsigned long long>(r1.replayed), static_cast<unsigned long long>(r_host.replayed));
        return 22;
    }
    if (std::memcmp(r1.digest, r4.digest, 32) != 0 ||
        std::memcmp(r1.digest, r8.digest, 32) != 0 ||
        std::memcmp(r1.digest, r_host.digest, 32) != 0) {
        char h1[65], hh[65];
        formatHex(r1.digest, h1);
        formatHex(r_host.digest, hh);
        std::fprintf(stderr, "FAIL: digest mismatch 1t=%s host8t=%s\n", h1, hh);
        return 23;
    }
    if (host_pool.dispatchCount() != 60u) {
        std::fprintf(stderr, "FAIL: expected 60 host dispatches, got %llu\n",
            static_cast<unsigned long long>(host_pool.dispatchCount()));
        return 24;
    }
    if (tracker.alloc_calls.load() == 0 ||
        tracker.live_allocs.load() != 0 ||
        tracker.live_bytes.load() != 0 ||
        tracker.alloc_calls.load() != tracker.free_calls.load()) {
        std::fprintf(
            stderr,
            "FAIL: allocator leak/mismatch allocs=%llu frees=%llu live_allocs=%lld live_bytes=%lld\n",
            static_cast<unsigned long long>(tracker.alloc_calls.load()),
            static_cast<unsigned long long>(tracker.free_calls.load()),
            static_cast<long long>(tracker.live_allocs.load()),
            static_cast<long long>(tracker.live_bytes.load())
        );
        return 25;
    }

    char hex[65];
    formatHex(r_host.digest, hex);
    std::printf(
        "{\"ok\":true,\"entities\":%zu,\"frames\":60,\"replayed\":%llu,\"staleRejected\":%llu,"
        "\"hostDispatches\":%llu,\"allocCalls\":%llu,\"reallocCalls\":%llu,\"freeCalls\":%llu,"
        "\"peakBytes\":%lld,\"digest\":\"%s\"}\n",
        r_host.live_count,
        static_cast<unsigned long long>(r_host.replayed),
        static_cast<unsigned long long>(r_host.rejected_stale),
        static_cast<unsigned long long>(host_pool.dispatchCount()),
        static_cast<unsigned long long>(tracker.alloc_calls.load()),
        static_cast<unsigned long long>(tracker.realloc_calls.load()),
        static_cast<unsigned long long>(tracker.free_calls.load()),
        static_cast<long long>(tracker.peak_bytes.load()),
        hex
    );
    return 0;
}
