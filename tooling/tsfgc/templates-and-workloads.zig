// SPDX-License-Identifier: MIT
//! Embedded Project Templates (`minimal`, `ecs-game`, `c-host`) and 5 Standard `tsfgc bench` Workloads.
const std = @import("std");

pub const BenchWorkload = struct {
    id: []const u8,
    title: []const u8,
    category: []const u8,
    entry: []const u8,
    args: []const []const u8,
    fuel: u64,
    default_iters: usize,
    rows_processed: ?u64 = null,
    source: []const u8,
};

pub const STANDARD_WORKLOADS = [_]BenchWorkload{
    .{
        .id = "scalar-loop",
        .title = "Dense scalar numerical loop",
        .category = "scalar",
        .entry = "main",
        .args = &.{"20000"},
        .fuel = 200_000,
        .default_iters = 5,
        .source =
        \\// SPDX-License-Identifier: MIT
        \\export function main(n: i32): i32 {
        \\  let acc: i32 = 17;
        \\  let fsum: f32 = 0.0;
        \\  const stepF: f32 = 0.25;
        \\  for (let i: i32 = 0; i < n; i++) {
        \\    acc = acc + (i * 3 - 1);
        \\    acc = acc ^ (i + 7);
        \\    fsum = fsum + stepF;
        \\  }
        \\  return acc + toI32(fsum);
        \\}
        \\
        ,
    },
    .{
        .id = "poly-dispatch",
        .title = "Polymorphic object & closure dispatch",
        .category = "dispatch",
        .entry = "main",
        .args = &.{"400"},
        .fuel = 200_000,
        .default_iters = 5,
        .source =
        \\// SPDX-License-Identifier: MIT
        \\class Shape {
        \\  x: i32;
        \\  y: i32;
        \\  constructor(x: i32, y: i32) {
        \\    this.x = x;
        \\    this.y = y;
        \\  }
        \\  score(k: i32): i32 {
        \\    return this.x + this.y + k;
        \\  }
        \\}
        \\class Circle extends Shape {
        \\  r: i32;
        \\  constructor(x: i32, y: i32, r: i32) {
        \\    super(x, y);
        \\    this.r = r;
        \\  }
        \\  score(k: i32): i32 {
        \\    this.x += 1;
        \\    return this.x * k + this.y + this.r;
        \\  }
        \\}
        \\class Rect extends Shape {
        \\  w: i32;
        \\  constructor(x: i32, y: i32, w: i32) {
        \\    super(x, y);
        \\    this.w = w;
        \\  }
        \\  score(k: i32): i32 {
        \\    this.y += 2;
        \\    return this.x + this.y * k + this.w;
        \\  }
        \\}
        \\function makeMixer(seed: i32): (v: i32) => i32 {
        \\  let state: i32 = seed;
        \\  function apply(v: i32): i32 {
        \\    state = state + v;
        \\    return state;
        \\  }
        \\  return apply;
        \\}
        \\export function main(rounds: i32): i32 {
        \\  const a: Shape = new Circle(3, 5, 7);
        \\  const b: Shape = new Rect(4, 6, 9);
        \\  const mix: (v: i32) => i32 = makeMixer(11);
        \\  let total: i32 = 0;
        \\  for (let i: i32 = 0; i < rounds; i++) {
        \\    const s: Shape = (i & 1) === 0 ? a : b;
        \\    total = total + mix(s.score(3));
        \\  }
        \\  return total;
        \\}
        \\
        ,
    },
    .{
        .id = "zero-gc-span",
        .title = "Zero-GC Scratch/Span batch loop",
        .category = "span",
        .entry = "main",
        .args = &.{"100"},
        .fuel = 500_000,
        .default_iters = 5,
        .source =
        \\// SPDX-License-Identifier: MIT
        \\function buildScratch(halfLen: i32): i32[] {
        \\  const out: i32[] = [];
        \\  for (let i: i32 = 0; i < halfLen; i++) {
        \\    out.push((i * 7 + 3) & 255);
        \\  }
        \\  for (let i: i32 = 0; i < halfLen; i++) {
        \\    out.push(0);
        \\  }
        \\  return out;
        \\}
        \\const SCRATCH_BUF: i32[] = buildScratch(256);
        \\@no_gc
        \\@no_host_io
        \\function spanBatchKernel(buf: Span<i32>, rounds: i32): i32 {
        \\  let acc: i32 = 0;
        \\  const half: u32 = 256;
        \\  for (let r: i32 = 0; r < rounds; r++) {
        \\    for (let i: u32 = 0; i < half; i++) {
        \\      const v: i32 = buf[i];
        \\      buf[i + half] = v + r;
        \\      acc = acc + v;
        \\    }
        \\    acc = acc + buf[256];
        \\  }
        \\  return acc;
        \\}
        \\@no_gc
        \\@no_host_io
        \\function spanChecksum(rd: ReadSpan<i32>): i32 {
        \\  let sum: i32 = rd[0];
        \\  const len: u32 = rd.length;
        \\  for (let i: u32 = 0; i < len; i++) {
        \\    sum = sum + rd[i];
        \\  }
        \\  return sum;
        \\}
        \\export function main(rounds: i32): i32 {
        \\  let total: i32 = 0;
        \\  {
        \\    const wr: Span<i32> = mutSpan(SCRATCH_BUF, 0, 512);
        \\    total = spanBatchKernel(wr, rounds);
        \\  }
        \\  {
        \\    const rd: ReadSpan<i32> = readSpan(SCRATCH_BUF, 256, 256);
        \\    total = total + spanChecksum(rd);
        \\  }
        \\  return total;
        \\}
        \\
        ,
    },
    .{
        .id = "ecs-soa-integrate",
        .title = "ECS 100k-row SoA integrate",
        .category = "ecs-soa",
        .entry = "main",
        .args = &.{"100"},
        .fuel = 1_000_000,
        .default_iters = 3,
        .rows_processed = 100_000,
        .source =
        \\// SPDX-License-Identifier: MIT
        \\const ROW_COUNT: u32 = 1000;
        \\function buildSoaArena(rows: i32): f32[] {
        \\  const out: f32[] = [];
        \\  for (let i: i32 = 0; i < rows; i++) { out.push(toF32(i) * 0.25 + 1.0); }
        \\  for (let i: i32 = 0; i < rows; i++) { out.push(toF32(i) * -0.125 + 2.0); }
        \\  for (let i: i32 = 0; i < rows; i++) { out.push(0.0); }
        \\  for (let i: i32 = 0; i < rows; i++) { out.push(0.0); }
        \\  for (let i: i32 = 0; i < rows; i++) { out.push(toF32(i) * 0.0625 + 1.5); }
        \\  for (let i: i32 = 0; i < rows; i++) { out.push(toF32(i) * -0.03125 - 0.5); }
        \\  return out;
        \\}
        \\const SOA_ARENA: f32[] = buildSoaArena(1000);
        \\@no_gc
        \\@no_host_io
        \\function integrateSoa(soa: Span<f32>, ticks: i32): f32 {
        \\  const n: u32 = ROW_COUNT;
        \\  const offPy0: u32 = 1000;
        \\  const offPx: u32 = 2000;
        \\  const offPy: u32 = 3000;
        \\  const offVx: u32 = 4000;
        \\  const offVy: u32 = 5000;
        \\  for (let i: u32 = 0; i < n; i++) {
        \\    soa[offPx + i] = soa[i];
        \\    soa[offPy + i] = soa[offPy0 + i];
        \\  }
        \\  const dt: f32 = 0.015625;
        \\  for (let t: i32 = 0; t < ticks; t++) {
        \\    for (let i: u32 = 0; i < n; i++) {
        \\      soa[offPx + i] = soa[offPx + i] + soa[offVx + i] * dt;
        \\      soa[offPy + i] = soa[offPy + i] + soa[offVy + i] * dt;
        \\    }
        \\  }
        \\  let checksum: f32 = 0.0;
        \\  for (let i: u32 = 0; i < n; i++) {
        \\    checksum = checksum + soa[offPx + i];
        \\    checksum = checksum + soa[offPy + i];
        \\  }
        \\  return checksum;
        \\}
        \\export function main(ticks: i32): f32 {
        \\  const soa: Span<f32> = mutSpan(SOA_ARENA, 0, 6000);
        \\  return integrateSoa(soa, ticks);
        \\}
        \\
        ,
    },
    .{
        .id = "binary-codec",
        .title = "Endian binary/array processing",
        .category = "binary",
        .entry = "main",
        .args = &.{"40"},
        .fuel = 500_000,
        .default_iters = 5,
        .source =
        \\// SPDX-License-Identifier: MIT
        \\const PACKET_BYTES: u32 = 1024;
        \\function makeByteBuf(len: i32): u8[] {
        \\  const out: u8[] = [];
        \\  for (let i: i32 = 0; i < len; i++) {
        \\    out.push(wrapU8(0));
        \\  }
        \\  return out;
        \\}
        \\const PKT_BUF: u8[] = makeByteBuf(1024);
        \\@no_gc
        \\@no_host_io
        \\function writeU32LE(buf: Span<u8>, off: u32, v: u32): void {
        \\  buf[off] = wrapU8(v & 255);
        \\  buf[off + 1] = wrapU8((v >>> 8) & 255);
        \\  buf[off + 2] = wrapU8((v >>> 16) & 255);
        \\  buf[off + 3] = wrapU8((v >>> 24) & 255);
        \\}
        \\@no_gc
        \\@no_host_io
        \\function readU32LE(buf: Span<u8>, off: u32): u32 {
        \\  const b0: u32 = wrapU32(buf[off]);
        \\  const b1: u32 = wrapU32(buf[off + 1]);
        \\  const b2: u32 = wrapU32(buf[off + 2]);
        \\  const b3: u32 = wrapU32(buf[off + 3]);
        \\  return wrapU32(b0 | (b1 << 8) | (b2 << 16) | (b3 << 24));
        \\}
        \\@no_gc
        \\@no_host_io
        \\function writeU32BE(buf: Span<u8>, off: u32, v: u32): void {
        \\  buf[off] = wrapU8((v >>> 24) & 255);
        \\  buf[off + 1] = wrapU8((v >>> 16) & 255);
        \\  buf[off + 2] = wrapU8((v >>> 8) & 255);
        \\  buf[off + 3] = wrapU8(v & 255);
        \\}
        \\@no_gc
        \\@no_host_io
        \\function readU32BE(buf: Span<u8>, off: u32): u32 {
        \\  const b0: u32 = wrapU32(buf[off]);
        \\  const b1: u32 = wrapU32(buf[off + 1]);
        \\  const b2: u32 = wrapU32(buf[off + 2]);
        \\  const b3: u32 = wrapU32(buf[off + 3]);
        \\  return wrapU32((b0 << 24) | (b1 << 16) | (b2 << 8) | b3);
        \\}
        \\@no_gc
        \\@no_host_io
        \\function encodeBatch(buf: Span<u8>, round: u32): void {
        \\  for (let i: u32 = 0; i < 64; i++) {
        \\    const base: u32 = i * 16;
        \\    const id: u32 = wrapU32(round * 64 + i + 1);
        \\    const flags: u32 = wrapU32((id * 2654435) ^ 1431655765);
        \\    const valF: f32 = toF32(i) * 0.5 + toF32(round) * 0.25;
        \\    writeU32LE(buf, base, id);
        \\    writeU32BE(buf, base + 4, flags);
        \\    writeU32LE(buf, base + 8, f32ToU32Bits(valF));
        \\    writeU32BE(buf, base + 12, wrapU32(id ^ flags));
        \\  }
        \\}
        \\@no_gc
        \\@no_host_io
        \\function decodeBatch(buf: Span<u8>): u32 {
        \\  let hash: u32 = 2166136261;
        \\  for (let i: u32 = 0; i < 64; i++) {
        \\    const base: u32 = i * 16;
        \\    const id: u32 = readU32LE(buf, base);
        \\    const flags: u32 = readU32BE(buf, base + 4);
        \\    const fbits: u32 = readU32LE(buf, base + 8);
        \\    const fval: f32 = u32BitsToF32(fbits);
        \\    const tag: u32 = readU32BE(buf, base + 12);
        \\    const check: u32 = wrapU32(id ^ flags ^ tag ^ f32ToU32Bits(fval + 1.0));
        \\    hash = wrapU32((hash ^ check) * 16777619);
        \\  }
        \\  return hash;
        \\}
        \\export function main(rounds: i32): u32 {
        \\  const buf: Span<u8> = mutSpan(PKT_BUF, 0, PACKET_BYTES);
        \\  let total: u32 = 0;
        \\  for (let r: i32 = 0; r < rounds; r++) {
        \\    encodeBatch(buf, wrapU32(r));
        \\    total = wrapU32(total ^ decodeBatch(buf));
        \\  }
        \\  return total;
        \\}
        \\
        ,
    },
};

pub const MINIMAL_MAIN_TS =
    \\// SPDX-License-Identifier: MIT
    \\@no_alloc
    \\@no_gc
    \\@no_host_io
    \\export function compute(n: i32): i32 {
    \\  let acc: i32 = 0;
    \\  for (let i: i32 = 1; i <= n; i++) {
    \\    acc = acc + i;
    \\  }
    \\  return acc;
    \\}
    \\
    \\export function main(): i32 {
    \\  return compute(10);
    \\}
    \\
;

pub const ECS_COMPONENTS_TS =
    \\// SPDX-License-Identifier: MIT
    \\@component
    \\export class Position {
    \\  x: f32 = 0.0;
    \\  y: f32 = 0.0;
    \\}
    \\
    \\@component
    \\export class Velocity {
    \\  vx: f32 = 1.0;
    \\  vy: f32 = 0.5;
    \\}
    \\
    \\@no_alloc
    \\@no_gc
    \\@no_host_io
    \\export function integrateStep(px: f32, vx: f32, dt: f32): f32 {
    \\  return px + vx * dt;
    \\}
    \\
;

pub const ECS_MAIN_TS =
    \\// SPDX-License-Identifier: MIT
    \\import { Position, Velocity, integrateStep } from './components';
    \\
    \\@system
    \\export function integrate(q: Query<[Write<Position>, Read<Velocity>]>, dt: f32): void {
    \\  for (const [pos, vel] of q) {
    \\    pos.x = integrateStep(pos.x, vel.vx, dt);
    \\    pos.y = integrateStep(pos.y, vel.vy, dt);
    \\  }
    \\}
    \\
    \\function makeSimBuffer(count: i32): f32[] {
    \\  const buf: f32[] = [];
    \\  for (let i: i32 = 0; i < count; i++) { buf.push(toF32(i)); }
    \\  for (let i: i32 = 0; i < count; i++) { buf.push(2.0); }
    \\  return buf;
    \\}
    \\
    \\const SIM_SOA: f32[] = makeSimBuffer(32);
    \\
    \\@no_alloc
    \\@no_gc
    \\@no_host_io
    \\export function integrateSoa(soa: Span<f32>, count: u32, dt: f32): i32 {
    \\  let acc: f32 = 0.0;
    \\  for (let i: u32 = 0; i < count; i++) {
    \\    const nextX: f32 = integrateStep(soa[i], soa[count + i], dt);
    \\    soa[i] = nextX;
    \\    acc = acc + nextX;
    \\  }
    \\  return toI32(acc);
    \\}
    \\
    \\export function main(): i32 {
    \\  const view: Span<f32> = mutSpan(SIM_SOA, 0, 64);
    \\  return integrateSoa(view, 32, 0.5);
    \\}
    \\
;

pub const CHOST_MAIN_TS =
    \\// SPDX-License-Identifier: MIT
    \\@value
    \\@abi
    \\export class FrameConfig {
    \\  dtMs: i32 = 16;
    \\  flags: i32 = 10;
    \\}
    \\
    \\@no_alloc
    \\@no_gc
    \\@no_host_io
    \\export function step_frame(dt_ms: i32, flags: i32): i32 {
    \\  return dt_ms * 2 + flags;
    \\}
    \\
    \\export function main(): i32 {
    \\  return step_frame(16, 10);
    \\}
    \\
;

pub const CHOST_MAIN_C =
    \\/* SPDX-License-Identifier: MIT */
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\#include "tsfg_runtime.h"
    \\
    \\int main(int argc, char **argv) {
    \\  uint32_t abi = tsfg_runtime_abi_version();
    \\  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 1024u * 1024u, 1u);
    \\  if (!eng) {
    \\    fprintf(stderr, "tsfg_engine_create failed\n");
    \\    return 1;
    \\  }
    \\  tsfg_rt_reset_call(eng, 100000u, 64u);
    \\  uint64_t fuel = tsfg_rt_get_fuel(eng);
    \\  int32_t eval_result = 0;
    \\  int has_eval = 0;
    \\  if (argc >= 2 && argv[1] && argv[1][0] != '\0') {
    \\    FILE *fp = fopen(argv[1], "rb");
    \\    if (fp) {
    \\      fseek(fp, 0, SEEK_END);
    \\      long sz = ftell(fp);
    \\      fseek(fp, 0, SEEK_SET);
    \\      if (sz > 0) {
    \\        uint8_t *buf = (uint8_t *)malloc((size_t)sz);
    \\        if (buf) {
    \\          size_t n = fread(buf, 1, (size_t)sz, fp);
    \\          if (n == (size_t)sz) {
    \\            uint32_t fn_idx = (argc >= 3) ? (uint32_t)strtoul(argv[2], NULL, 10) : 0u;
    \\            int32_t rc = tsfg_engine_eval_i32(eng, buf, n, fn_idx, 16, 10, &eval_result);
    \\            if (rc == 0) has_eval = 1;
    \\          }
    \\          free(buf);
    \\        }
    \\      }
    \\      fclose(fp);
    \\    }
    \\  }
    \\  tsfg_engine_destroy(eng);
    \\  printf("{\"status\":\"ok\",\"abiVersion\":%u,\"fuel\":%llu,\"evaluated\":%s,\"result\":%d}\n",
    \\    abi, (unsigned long long)fuel, has_eval ? "true" : "false", eval_result);
    \\  return 0;
    \\}
    \\
;
