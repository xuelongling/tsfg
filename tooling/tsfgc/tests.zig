// SPDX-License-Identifier: MIT
//! Comprehensive Unit & Integration Test Suite for the Zig 0.17.1 Master CLI (`tooling/tsfgc/`).
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");
const fe_mod = @import("frontend-client.zig");
const core_mod = @import("core-ir-bridge.zig");
const compile_run = @import("cmd-compile-run.zig");
const aot_mod = @import("aot-linker.zig");
const pkg_mod = @import("pkg-manager.zig");
const pkg_deps = @import("pkg-deps.zig");
const workspace_build = @import("workspace-build.zig");
const init_bench_trace = @import("cmd-init-bench-trace.zig");
const bindgen_mod = @import("bindgen.zig");
const audit_mod = @import("cmd-release-audit.zig");
const dap_proto = @import("dap/dap-protocol.zig");
const dap_server = @import("dap/dap-server.zig");
const inspector = @import("dap/vm-inspector.zig");
const diff_mod = @import("watch/hir-contract-diff.zig");
const tx_mod = @import("watch/module-tx.zig");
const tweak_mod = @import("watch/tweak-rpc.zig");

fn buildSampleAddTbc(allocator: std.mem.Allocator) ![]u8 {
    var fn_id: [32]u8 = @splat(0);
    fn_id[0] = 0x42;
    const ops = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 10 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1, .start = 11, .end = 25 },
        .{ .op = .ret, .a = 2, .start = 26, .end = 35 },
    };
    const fns = [_]rt.bytecode.RawFnSpec{.{
        .function_id = fn_id,
        .param_count = 2,
        .reg_count = 3,
        .is_exported = true,
        .name = "main",
        .ops = &ops,
    }};
    return rt.bytecode.encodeModule(allocator, .{
        .module_id = @splat(1),
        .abi_hash = @splat(2),
        .static_schema_hash = @splat(3),
        .functions = &fns,
        .force_v3 = true,
    });
}

test "args parser covers all N6/N7 subcommands and forbids fast-dev in build/release" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const v = try args_mod.parseArgs(a, &.{"version"});
    try std.testing.expect(v == .version);

    const h0 = try args_mod.parseArgs(a, &.{});
    try std.testing.expect(h0 == .help and h0.help.exit_code == 2);

    const h1 = try args_mod.parseArgs(a, &.{"--help"});
    try std.testing.expect(h1 == .help and h1.help.exit_code == 0);

    const chk = try args_mod.parseArgs(a, &.{ "check", "foo.ts", "--timings" });
    try std.testing.expect(chk == .check and chk.check.timings);

    const run_cmd = try args_mod.parseArgs(a, &.{ "run", "a.ts", "--entry", "add", "--args", "10,20", "--fuel", "5000", "--unfused" });
    try std.testing.expect(run_cmd == .run);
    try std.testing.expectEqualStrings("add", run_cmd.run.entry);
    try std.testing.expectEqual(@as(usize, 2), run_cmd.run.args.len);
    try std.testing.expectEqual(@as(u64, 5000), run_cmd.run.fuel.?);
    try std.testing.expect(run_cmd.run.unfused);

    const bad_build = try args_mod.parseArgs(a, &.{ "build", ".", "--fast-dev" });
    try std.testing.expect(bad_build == .usage_error);

    const bad_aot = try args_mod.parseArgs(a, &.{ "aot", "x.ts", "--fast-dev", "--profile", "release" });
    try std.testing.expect(bad_aot == .usage_error);

    const aot_fd = try args_mod.parseArgs(a, &.{ "aot", "x.ts", "--fast-dev", "--mode", "obj" });
    try std.testing.expect(aot_fd == .aot);
    try std.testing.expectEqualStrings("debug", aot_fd.aot.profile);
    try std.testing.expectEqualStrings("obj", aot_fd.aot.mode);

    const bench_inc = try args_mod.parseArgs(a, &.{ "bench", "--compiler-incremental", "--iters", "10", "--warmup", "2", "--json" });
    try std.testing.expect(bench_inc == .bench and bench_inc.bench.compiler_incremental and bench_inc.bench.json);
    try std.testing.expectEqual(@as(usize, 10), bench_inc.bench.iters.?);

    const w = try args_mod.parseArgs(a, &.{ "watch", "app.ts", "--fast-link", "--timings" });
    try std.testing.expect(w == .service and w.service.fast_link);
    try std.testing.expectEqualStrings("app.ts", w.service.watch_file.?);
    try std.testing.expectEqualStrings("three_phase", w.service.tier);

    const aud = try args_mod.parseArgs(a, &.{ "audit", "--sdk", "dist/sdk", "--skip-isa" });
    try std.testing.expect(aud == .audit and aud.audit.skip_isa);
    try std.testing.expectEqualStrings("dist/sdk", aud.audit.sdk_dir.?);

    const bad_trace = try args_mod.parseArgs(a, &.{ "trace", "main.ts" });
    try std.testing.expect(bad_trace == .usage_error);

    // #8: CLI help documents --mode hot-dll and hot-so clearly
    try std.testing.expect(std.mem.indexOf(u8, args_mod.HELP_TEXT, "hot-dll") != null);
    try std.testing.expect(std.mem.indexOf(u8, args_mod.HELP_TEXT, "hot-so") != null);
    try std.testing.expect(std.mem.indexOf(u8, args_mod.HELP_TEXT, "tsfg_hot_bind_host_api") != null);
    const aot_help = try args_mod.parseArgs(a, &.{ "aot", "--help" });
    try std.testing.expect(aot_help == .help and std.mem.indexOf(u8, aot_help.help.text, "hot-dll") != null);
    const aot_hot = try args_mod.parseArgs(a, &.{ "aot", "x.ts", "--mode", "hot-dll" });
    try std.testing.expect(aot_hot == .aot and std.mem.eql(u8, aot_hot.aot.mode, "hot-dll"));
}

test "TSFGIPC1 binary frame header encode/decode and adversarial bounds rejection" {
    const hdr = fe_mod.FrameHeader{
        .op = @intFromEnum(fe_mod.IpcOp.compile_hir_bin),
        .flags = fe_mod.IpcFlags.EMIT_TIMINGS | fe_mod.IpcFlags.INCLUDE_MODULE_GRAPH,
        .payload_len = 4096,
    };
    const encoded = hdr.encode();
    const decoded = try fe_mod.FrameHeader.decode(&encoded);
    try std.testing.expectEqual(hdr.op, decoded.op);
    try std.testing.expectEqual(hdr.flags, decoded.flags);
    try std.testing.expectEqual(hdr.payload_len, decoded.payload_len);

    // Bad magic rejected
    var bad_magic = encoded;
    bad_magic[0] = 'X';
    try std.testing.expectError(error.InvalidFrameMagic, fe_mod.FrameHeader.decode(&bad_magic));

    // Truncated rejected
    try std.testing.expectError(error.TruncatedFrameHeader, fe_mod.FrameHeader.decode(encoded[0..12]));

    // Oversized (> 128 MiB) rejected
    var huge = encoded;
    std.mem.writeInt(u32, huge[12..16], fe_mod.IPC_MAX_PAYLOAD_LEN + 1, .little);
    try std.testing.expectError(error.FramePayloadTooLarge, fe_mod.FrameHeader.decode(&huge));

    // JS extension gate
    try std.testing.expect(fe_mod.isForbiddenJsPath("foo/bar.js"));
    try std.testing.expect(fe_mod.isForbiddenJsPath("foo/bar.mjs"));
    try std.testing.expect(!fe_mod.isForbiddenJsPath("foo/bar.ts"));
}

test "CLI --args static type & bit-width range validation parity" {
    const alloc = std.testing.allocator;

    // Valid i8 + u32 + f32 + bool
    const ptypes = [_][]const u8{ "i8", "u32", "f32", "bool" };
    switch (try compile_run.validateAndNormalizeCliArgs(alloc, &.{ "-128", "4294967295", "3.5", "true" }, &ptypes, "compute")) {
        .ok => |norm| {
            defer {
                for (norm) |s| alloc.free(s);
                alloc.free(norm);
            }
            try std.testing.expectEqualStrings("i8:-128", norm[0]);
            try std.testing.expectEqualStrings("u32:4294967295", norm[1]);
            try std.testing.expectEqualStrings("f32:3.5", norm[2]);
            try std.testing.expectEqualStrings("true", norm[3]);
        },
        .reject => |msg| {
            alloc.free(msg);
            return error.UnexpectedReject;
        },
    }

    // Out-of-range u8 rejected
    const u8_pt = [_][]const u8{"u8"};
    switch (try compile_run.validateAndNormalizeCliArgs(alloc, &.{"256"}, &u8_pt, "f")) {
        .ok => |norm| {
            for (norm) |s| alloc.free(s);
            alloc.free(norm);
            return error.ExpectedReject;
        },
        .reject => |msg| {
            defer alloc.free(msg);
            try std.testing.expect(std.mem.indexOf(u8, msg, "r05-arg-type-mismatch") != null);
        },
    }

    // Mismatched explicit prefix rejected
    const i32_pt = [_][]const u8{"i32"};
    switch (try compile_run.validateAndNormalizeCliArgs(alloc, &.{"i64:42"}, &i32_pt, "f")) {
        .ok => |norm| {
            for (norm) |s| alloc.free(s);
            alloc.free(norm);
            return error.ExpectedReject;
        },
        .reject => |msg| {
            defer alloc.free(msg);
            try std.testing.expect(std.mem.indexOf(u8, msg, "r05-arg-type-mismatch") != null);
        },
    }
}

test "In-process Zig VM executes TSFGR05B v3 bytecode without spawning tsfg-vm.exe" {
    const alloc = std.testing.allocator;
    const tbc = try buildSampleAddTbc(alloc);
    defer alloc.free(tbc);

    const exec = try compile_run.executeBytecodeInProcess(
        alloc,
        std.testing.io,
        tbc,
        "main",
        &.{},
        null,
        &.{ "19", "23" },
        &.{ "i32", "i32" },
        10_000,
        false,
        null,
        null,
        null,
    );
    defer alloc.free(exec.result_json);

    try std.testing.expectEqual(@as(u8, 0), exec.exit_code);
    try std.testing.expectEqual(rt.vm.OutcomeStatus.ok, exec.status);
    try std.testing.expectEqual(@as(i32, 42), exec.i32_val);
    try std.testing.expect(std.mem.indexOf(u8, exec.result_json, "\"i32\":42") != null);

    // Disassembly check
    const disasm_json = try inspector.inspectTbcToJsonAlloc(alloc, tbc);
    defer alloc.free(disasm_json);
    try std.testing.expect(std.mem.indexOf(u8, disasm_json, "\"op\":\"add_i32\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, disasm_json, "\"name\":\"main\"") != null);
}

test "tpkg archive sealing, verification, and tamper rejection" {
    const alloc = std.testing.allocator;
    const tbc = try buildSampleAddTbc(alloc);
    defer alloc.free(tbc);

    const abi_hash = "sha256:1111111111111111111111111111111111111111111111111111111111111111";
    const sealed = try pkg_mod.sealTpkgAlloc(
        alloc,
        "demo_pkg",
        "1.0.0",
        abi_hash,
        "{\"abi\":1}\n",
        "{\"tmeta\":1}\n",
        tbc,
        &.{"main"},
        "export declare function main(a: i32, b: i32): i32;\n",
        "pub const X = 1;\n",
    );
    defer alloc.free(sealed.bytes);
    defer alloc.free(sealed.digest);

    var loaded = try pkg_mod.loadAndVerifyTpkg(alloc, sealed.bytes, abi_hash, rt.r04_identity.CURRENT_CONTRACT_SET_ID);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("demo_pkg", loaded.name);
    try std.testing.expectEqualStrings("1.0.0", loaded.version);
    try std.testing.expectEqual(@as(usize, 1), loaded.exports.len);
    try std.testing.expectEqualSlices(u8, tbc, loaded.bytecode);

    // Tampered archive rejected
    var tampered = try alloc.dupe(u8, sealed.bytes);
    defer alloc.free(tampered);
    const idx = std.mem.indexOf(u8, tampered, "demo_pkg").?;
    tampered[idx] = 'X';
    try std.testing.expectError(error.TpkgTampered, pkg_mod.loadAndVerifyTpkg(alloc, tampered, null, null));
}

test "tpkg v1 sourceModules embedding, deterministic ordering, and /node_modules virtual mounting" {
    const alloc = std.testing.allocator;
    const tbc = try buildSampleAddTbc(alloc);
    defer alloc.free(tbc);

    const abi_hash = "sha256:2222222222222222222222222222222222222222222222222222222222222222";
    const sources_a = [_]pkg_deps.SourceModuleRef{
        .{ .path = "src/lib.ts", .content = "import { helper } from \"./helper\";\nexport function add(a: i32): i32 { return helper(a); }\n" },
        .{ .path = "src/helper.ts", .content = "export function helper(x: i32): i32 { return x + 1; }\n" },
    };
    const sources_b = [_]pkg_deps.SourceModuleRef{
        .{ .path = "src/helper.ts", .content = "export function helper(x: i32): i32 { return x + 1; }\n" },
        .{ .path = "src/lib.ts", .content = "import { helper } from \"./helper\";\nexport function add(a: i32): i32 { return helper(a); }\n" },
    };

    const s1 = try pkg_mod.sealTpkgWithSourcesAlloc(
        alloc,
        "@demo/math",
        "1.0.0",
        abi_hash,
        "{\"abi\":1}\n",
        "{\"tmeta\":1}\n",
        tbc,
        &.{"add"},
        "export declare function add(a: i32): i32;\n",
        "pub const X = 1;\n",
        "src/lib.ts",
        &sources_a,
    );
    defer alloc.free(s1.bytes);
    defer alloc.free(s1.digest);

    const s2 = try pkg_mod.sealTpkgWithSourcesAlloc(
        alloc,
        "@demo/math",
        "1.0.0",
        abi_hash,
        "{\"abi\":1}\n",
        "{\"tmeta\":1}\n",
        tbc,
        &.{"add"},
        "export declare function add(a: i32): i32;\n",
        "pub const X = 1;\n",
        "src/lib.ts",
        &sources_b,
    );
    defer alloc.free(s2.bytes);
    defer alloc.free(s2.digest);

    // RF-01 determinism: different input ordering produces byte-identical .tpkg
    try std.testing.expectEqualStrings(s1.digest, s2.digest);
    try std.testing.expectEqualSlices(u8, s1.bytes, s2.bytes);

    var loaded = try pkg_mod.loadAndVerifyTpkg(alloc, s1.bytes, abi_hash, rt.r04_identity.CURRENT_CONTRACT_SET_ID);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("src/lib.ts", loaded.entry_module);
    try std.testing.expectEqual(@as(usize, 2), loaded.source_modules.len);
    try std.testing.expectEqualStrings("src/helper.ts", loaded.source_modules[0].path);
    try std.testing.expectEqualStrings("src/lib.ts", loaded.source_modules[1].path);

    // Virtual mounting emits /node_modules/@demo/math/{src/helper.ts,src/lib.ts,index.ts}
    var mounted = std.StringHashMapUnmanaged(void).empty;
    defer mounted.deinit(alloc);
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |s| alloc.free(s);
        owned.deinit(alloc);
    }
    var vfiles: std.ArrayList(fe_mod.VirtualFile) = .empty;
    defer vfiles.deinit(alloc);

    try pkg_deps.mountTpkgVirtualFiles(
        alloc,
        "@demo/math",
        loaded.entry_module,
        loaded.source_modules,
        loaded.dts_declarations,
        &mounted,
        &owned,
        &vfiles,
    );
    try std.testing.expectEqual(@as(usize, 3), vfiles.items.len);
    try std.testing.expectEqualStrings("/node_modules/@demo/math/src/helper.ts", vfiles.items[0].path);
    try std.testing.expectEqualStrings("/node_modules/@demo/math/src/lib.ts", vfiles.items[1].path);
    try std.testing.expectEqualStrings("/node_modules/@demo/math/index.ts", vfiles.items[2].path);
    try std.testing.expect(std.mem.indexOf(u8, vfiles.items[2].content, "export * from \"./src/lib\";") != null);

    // Relative import scanner ignores comments and captures relative specifiers
    const specs = try pkg_deps.extractRelativeImportsAlloc(
        alloc,
        "// import { x } from \"./commented\";\n/* export * from \"./block\"; */\nimport { a } from \"./real_a\";\nexport { b } from '../sub/real_b.ts';\nimport { pkg } from \"@dong/ui\";\n",
    );
    defer {
        for (specs) |sp| alloc.free(sp);
        alloc.free(specs);
    }
    try std.testing.expectEqual(@as(usize, 2), specs.len);
    try std.testing.expectEqualStrings("./real_a", specs[0]);
    try std.testing.expectEqualStrings("../sub/real_b.ts", specs[1]);
}

test "Native DAP inspector stepping, stackTrace, variables, evaluate, and Content-Length framing" {
    const alloc = std.testing.allocator;
    const tbc = try buildSampleAddTbc(alloc);
    defer alloc.free(tbc);

    const src = "export function main(a: i32, b: i32): i32 {\n  return a + b;\n}\n";
    var sess = try inspector.VmDebugSession.initFromBytecode(
        alloc,
        "/src/main.ts",
        src,
        "main",
        tbc,
        &.{},
        0,
        &.{ "7", "8" },
        10_000,
    );
    defer sess.deinit();

    const s0 = sess.start(true);
    try std.testing.expect(s0.stopped);
    try std.testing.expectEqualStrings("entry", s0.reason);

    const frames = try sess.getStackTraceAlloc(alloc);
    defer alloc.free(frames);
    try std.testing.expect(frames.len >= 1);
    try std.testing.expectEqualStrings("main", frames[0].name);

    const vars = try sess.getVariablesAlloc(alloc, 11);
    defer {
        for (vars) |*v| v.deinit(alloc);
        alloc.free(vars);
    }
    try std.testing.expect(vars.len >= 2);

    const ev = try sess.evaluateAlloc(alloc, "$pc");
    defer alloc.free(ev.result);
    try std.testing.expectEqualStrings("0", ev.result);

    const s1 = sess.stepIn();
    try std.testing.expect(s1.stopped);

    const end_out = sess.continueRun();
    try std.testing.expect(!end_out.stopped);
    try std.testing.expectEqual(@as(i32, 15), end_out.return_i32);

    // DAP framing & server protocol check
    const frame = try dap_proto.encodeDapFrameAlloc(alloc, "{\"seq\":1,\"command\":\"initialize\"}");
    defer alloc.free(frame);
    try std.testing.expectEqual(@as(?usize, 32), dap_proto.parseContentLength(frame));

    var sdk = try paths.SdkPaths.discover(alloc, std.testing.io);
    defer sdk.deinit();
    var srv = dap_server.DapServer.init(alloc, std.testing.io, &sdk);
    defer srv.deinit();
    const replies = try srv.handleMessageAlloc("{\"seq\":1,\"type\":\"request\",\"command\":\"initialize\"}");
    defer {
        for (replies) |r| alloc.free(r);
        alloc.free(replies);
    }
    try std.testing.expectEqual(@as(usize, 2), replies.len);
    try std.testing.expect(std.mem.indexOf(u8, replies[0], "\"supportsDisassembleRequest\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, replies[1], "\"event\":\"initialized\"") != null);
}

test "Watch hot-reload HIR contract diff, ModuleReloadTx, and tweak RPC normalization" {
    const alloc = std.testing.allocator;
    const base_tmeta =
        \\{"abiHash":"sha256:aa","staticSchemaHash":"sha256:ss1","initFnIndices":[],"globals":[{"name":"g","slot":0,"type":"i32"}],"functions":[{"index":0,"id":"fn:tick","name":"tick","kind":"function","exported":true,"signatureHash":"sha256:sig1","effectHash":"sha256:eff1","captureLayoutHash":"sha256:cap1","effects":[]}]}
    ;
    const good_tmeta =
        \\{"abiHash":"sha256:aa","staticSchemaHash":"sha256:ss1","initFnIndices":[],"globals":[{"name":"g","slot":0,"type":"i32"}],"functions":[{"index":0,"id":"fn:tick","name":"tick","kind":"function","exported":true,"signatureHash":"sha256:sig1","effectHash":"sha256:eff1","captureLayoutHash":"sha256:cap1","effects":[]}]}
    ;
    const bad_eff_tmeta =
        \\{"abiHash":"sha256:aa","staticSchemaHash":"sha256:ss1","initFnIndices":[],"globals":[{"name":"g","slot":0,"type":"i32"}],"functions":[{"index":0,"id":"fn:tick","name":"tick","kind":"function","exported":true,"signatureHash":"sha256:sig1","effectHash":"sha256:eff2","captureLayoutHash":"sha256:cap1","effects":["heap_alloc"]}]}
    ;
    const bad_schema_tmeta =
        \\{"abiHash":"sha256:aa","staticSchemaHash":"sha256:ss2","initFnIndices":[],"globals":[{"name":"g","slot":1,"type":"i32"}],"functions":[{"index":0,"id":"fn:tick","name":"tick","kind":"function","exported":true,"signatureHash":"sha256:sig1","effectHash":"sha256:eff1","captureLayoutHash":"sha256:cap1","effects":[]}]}
    ;

    var base = try diff_mod.parseModuleSnapshotFromTmeta(alloc, base_tmeta);
    defer base.deinit();
    var good = try diff_mod.parseModuleSnapshotFromTmeta(alloc, good_tmeta);
    defer good.deinit();
    var bad_eff = try diff_mod.parseModuleSnapshotFromTmeta(alloc, bad_eff_tmeta);
    defer bad_eff.deinit();
    var bad_schema = try diff_mod.parseModuleSnapshotFromTmeta(alloc, bad_schema_tmeta);
    defer bad_schema.deinit();

    var d_ok = try diff_mod.diffModuleContracts(alloc, &base, &good);
    defer d_ok.deinit();
    try std.testing.expectEqual(@as(usize, 0), d_ok.rejections.len);
    try std.testing.expectEqual(@as(usize, 1), d_ok.changed.len);

    var d_eff = try diff_mod.diffModuleContracts(alloc, &base, &bad_eff);
    defer d_eff.deinit();
    try std.testing.expectEqual(@as(usize, 1), d_eff.rejections.len);
    try std.testing.expectEqualStrings("r03-effect-no-alloc", d_eff.rejections[0].code);

    var d_sch = try diff_mod.diffModuleContracts(alloc, &base, &bad_schema);
    defer d_sch.deinit();
    try std.testing.expect(!d_sch.static_schema_compatible);
    try std.testing.expectEqualStrings("r09-static-schema-mismatch", d_sch.rejections[0].code);
    try std.testing.expectEqual(@as(usize, 1), d_sch.preserve_slots.len);
    try std.testing.expectEqual(@as(u32, 0), d_sch.preserve_slots[0].from_slot);
    try std.testing.expectEqual(@as(u32, 1), d_sch.preserve_slots[0].to_slot);

    const tx_stage = try tx_mod.buildMigrateStageJsonAlloc(alloc, "patch.tbc", d_sch.preserve_slots, &.{});
    defer alloc.free(tx_stage);
    try std.testing.expect(std.mem.indexOf(u8, tx_stage, "\"fromSlot\":0,\"toSlot\":1") != null);

    const tweak_line = try tweak_mod.buildTweakRpcLineAlloc(alloc, 7, "{\"components\":{\"Velocity\":{\"vx\":2.0}}}");
    defer alloc.free(tweak_line);
    try std.testing.expect(std.mem.indexOf(u8, tweak_line, "\"method\":\"tweak_components\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tweak_line, "\"Velocity\"") != null);
}

test "Release audit: PE/ELF forbidden deps, GLIBC ceiling, and x86-64-v2 disassembly check" {
    try std.testing.expect(audit_mod.isForbiddenRuntimeDep("tsfg_core_ir.dll"));
    try std.testing.expect(audit_mod.isForbiddenRuntimeDep("libLLVM-20.so"));
    try std.testing.expect(audit_mod.isForbiddenRuntimeDep("node.dll"));
    try std.testing.expect(!audit_mod.isForbiddenRuntimeDep("KERNEL32.dll"));
    try std.testing.expect(!audit_mod.isForbiddenRuntimeDep("libc.so.6"));

    try std.testing.expect(audit_mod.compareGlibcVersions("GLIBC_2.36", "2.36") == 0);
    try std.testing.expect(audit_mod.compareGlibcVersions("GLIBC_2.2.5", "2.36") < 0);
    try std.testing.expect(audit_mod.compareGlibcVersions("GLIBC_2.38", "2.36") > 0);

    const clean_disasm =
        "0000000000001000 <foo>:\n" ++
        "    1000:\t55                   \tpushq\t%rbp\n" ++
        "    1001:\t48 89 e5             \tmovq\t%rsp, %rbp\n" ++
        "    1004:\t01 f8                \taddl\t%edi, %eax\n" ++
        "    1006:\tc3                   \tretq\n";
    const s_clean = audit_mod.auditDisassemblyBaselineV2(clean_disasm);
    try std.testing.expect(s_clean.isBaselineV2Ok());
    try std.testing.expectEqual(@as(usize, 4), s_clean.instruction_count);

    const bad_avx_disasm =
        "0000000000001000 <bad>:\n" ++
        "    1000:\tc5 fc 58 c1          \tvaddps\t%ymm1, %ymm0, %ymm0\n" ++
        "    1004:\tc4 e2 7d b8 c2       \tvfmadd231ps\t%ymm2, %ymm0, %ymm0\n";
    const s_bad = audit_mod.auditDisassemblyBaselineV2(bad_avx_disasm);
    try std.testing.expect(!s_bad.isBaselineV2Ok());
    try std.testing.expectEqual(@as(usize, 2), s_bad.vex_count);
    try std.testing.expectEqual(@as(usize, 1), s_bad.fma_count);
}

test "CompileOptionsC & AOT target triple helpers match C-ABI header" {
    const opts = core_mod.CompileOptionsC{};
    try std.testing.expectEqual(@as(u32, 1), opts.abi_version);
    try std.testing.expectEqualStrings("x86_64-pc-windows-msvc", try aot_mod.targetToTriple("windows-x86_64-msvc"));
    try std.testing.expectEqualStrings("x86_64-unknown-linux-gnu", try aot_mod.targetToTriple("linux-x86_64-gnu"));
    try std.testing.expectError(error.UnsupportedTarget, aot_mod.targetToTriple("bogus-arch-os"));

    var sdk = try paths.SdkPaths.discover(std.testing.allocator, std.testing.io);
    defer sdk.deinit();
    const td = try sdk.tempDirAlloc("unit-probe");
    defer std.testing.allocator.free(td);
    try std.testing.expect(td.len > 0);
}

test "TSFGHIR2 64-byte header error-flag detection and DapServer setBreakpoints state" {
    const alloc = std.testing.allocator;
    var ok_hdr: [64]u8 = @splat(0);
    @memcpy(ok_hdr[0..8], "TSFGHIR2");
    std.mem.writeInt(u16, ok_hdr[8..10], 2, .little);
    std.mem.writeInt(u64, ok_hdr[56..64], 0, .little);
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, ok_hdr[56..64], .little) & 1);

    var err_hdr = ok_hdr;
    std.mem.writeInt(u64, err_hdr[56..64], 1, .little);
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, err_hdr[56..64], .little) & 1);

    var sdk = try paths.SdkPaths.discover(alloc, std.testing.io);
    defer sdk.deinit();
    var srv = dap_server.DapServer.init(alloc, std.testing.io, &sdk);
    defer srv.deinit();
    const replies = try srv.handleMessageAlloc("{\"seq\":2,\"type\":\"request\",\"command\":\"setBreakpoints\",\"arguments\":{\"breakpoints\":[{\"line\":4},{\"line\":12}]}}");
    defer {
        for (replies) |r| alloc.free(r);
        alloc.free(replies);
    }
    try std.testing.expectEqual(@as(usize, 1), replies.len);
    try std.testing.expect(std.mem.indexOf(u8, replies[0], "\"line\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, replies[0], "\"line\":12") != null);
    try std.testing.expectEqual(@as(usize, 2), srv.breakpoints.items.len);
}

test "DAP session skips duplicate unfused ops on same line visit and supports memoryReference disassemble" {
    const alloc = std.testing.allocator;
    var fn_id: [32]u8 = @splat(0);
    fn_id[0] = 0x77;
    const src =
        "export function main(a: i32, b: i32): i32 {\n" ++
        "  const c = a + b;\n" ++
        "  return c + 1;\n" ++
        "}\n";
    // Line 2 starts at offset 44, line 3 starts at offset 63
    const ops = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 46, .end = 61 },
        .{ .op = .add_i32, .dst = 2, .a = 0, .b = 1, .start = 46, .end = 61 },
        .{ .op = .const_i32, .dst = 3, .imm32 = 1, .start = 65, .end = 77 },
        .{ .op = .add_i32, .dst = 4, .a = 2, .b = 3, .start = 65, .end = 77 },
        .{ .op = .ret, .a = 4, .start = 65, .end = 77 },
    };
    const fns = [_]rt.bytecode.RawFnSpec{.{
        .function_id = fn_id,
        .param_count = 2,
        .reg_count = 5,
        .is_exported = true,
        .name = "main",
        .ops = &ops,
    }};
    const tbc = try rt.bytecode.encodeModule(alloc, .{
        .module_id = @splat(4),
        .abi_hash = @splat(5),
        .static_schema_hash = @splat(6),
        .functions = &fns,
        .force_v3 = true,
    });
    defer alloc.free(tbc);

    var sess = try inspector.VmDebugSession.initFromBytecode(
        alloc,
        "/src/multi.ts",
        src,
        "main",
        tbc,
        &.{},
        0,
        &.{ "10", "31" },
        10_000,
    );
    defer sess.deinit();

    // Breakpoint on line 2 (which has 2 bytecode ops) and line 3 (which has 3 bytecode ops)
    try sess.setBreakpoints(&.{ 2, 3 });
    const b1 = sess.start(false);
    try std.testing.expect(b1.stopped);
    try std.testing.expectEqualStrings("breakpoint", b1.reason);
    try std.testing.expectEqual(@as(u32, 0), sess.currentEvent().?.pc);

    // Continue from line 2 MUST advance to line 3 (pc=2), NOT stop on line 2's second op (pc=1)
    const b2 = sess.continueRun();
    try std.testing.expect(b2.stopped);
    try std.testing.expectEqualStrings("breakpoint", b2.reason);
    try std.testing.expectEqual(@as(u32, 2), sess.currentEvent().?.pc);

    // Continue from line 3 MUST run to termination (return 42), NOT stop on pc=3 or pc=4
    const fin = sess.continueRun();
    try std.testing.expect(!fin.stopped);
    try std.testing.expectEqualStrings("exited", fin.reason);
    try std.testing.expectEqual(@as(i32, 42), fin.return_i32);

    // Verify DapServer disassemble honors memoryReference "fn0:pc0"
    var sdk = try paths.SdkPaths.discover(alloc, std.testing.io);
    defer sdk.deinit();
    var srv = dap_server.DapServer.init(alloc, std.testing.io, &sdk);
    defer srv.deinit();
    srv.session = try inspector.VmDebugSession.initFromBytecode(alloc, "/src/multi.ts", src, "main", tbc, &.{}, 0, &.{ "1", "2" }, 10_000);
    _ = srv.session.?.start(true);
    const dis = try srv.handleMessageAlloc("{\"seq\":9,\"type\":\"request\",\"command\":\"disassemble\",\"arguments\":{\"memoryReference\":\"fn0:pc0\"}}");
    defer {
        for (dis) |r| alloc.free(r);
        alloc.free(dis);
    }
    try std.testing.expectEqual(@as(usize, 1), dis.len);
    try std.testing.expect(std.mem.indexOf(u8, dis[0], "\"address\":\"fn0:pc0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dis[0], "add_i32") != null);
}

test "Live TSFGIPC1 op=1 binary HIR -> in-process libtsfg_core_ir C-ABI (.tbc/.tmeta/AOT .obj/entry .obj)" {
    const alloc = std.testing.allocator;
    var env_fe: [1024]u8 = undefined;
    var env_lib: [1024]u8 = undefined;
    const fe_exe = rt.platform.getEnvBuf("TSFG_FRONTEND_EXE", &env_fe) orelse return;
    const core_lib = rt.platform.getEnvBuf("TSFG_CORE_IR_LIB", &env_lib) orelse return;
    if (!ju.fileExists(std.testing.io, fe_exe) or !ju.fileExists(std.testing.io, core_lib)) return;

    var sdk = try paths.SdkPaths.discover(alloc, std.testing.io);
    defer sdk.deinit();
    var fe = fe_mod.FrontendClient.init(alloc, std.testing.io, &sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(alloc, std.testing.io, &sdk);
    defer bridge.deinit();

    const src = "// SPDX-License-Identifier: MIT\nexport function main(x: i32): i32 { return x * 2 + 2; }\n";
    var pending = try fe.beginCompile(.{
        .root_file = "/src/cabi_live_test.ts",
        .files = &.{.{ .path = "/src/cabi_live_test.ts", .content = src }},
        .prefer_binary_hir = true,
        .resolve_imports_from_disk = false,
    });
    errdefer pending.deinit(alloc);
    bridge.preload();
    var fe_res = try fe.finishCompile(&pending);
    defer fe_res.deinit();

    try std.testing.expect(fe_res.ok);
    try std.testing.expect(fe_res.is_binary_hir);
    try std.testing.expect(fe_res.hir_payload.len >= 64);
    try std.testing.expectEqualStrings("TSFGHIR2", fe_res.hir_payload[0..8]);
    try std.testing.expect(try bridge.hasInProcessLibrary());

    // Emit bytecode + tmeta + AOT module .obj + native AOT entry .obj in ONE in-process C-ABI call
    var out = try bridge.compileHir(fe_res.hir_payload, true, .{
        .emit_flags = core_mod.EmitFlags.BYTECODE | core_mod.EmitFlags.TMETA |
            core_mod.EmitFlags.AOT_OBJ | core_mod.EmitFlags.AOT_ENTRY_OBJ | core_mod.EmitFlags.RELEASE_O2,
        .bytecode_version = 3,
        .entry_export_name = "main",
    });
    defer out.deinit();

    try std.testing.expectEqual(@as(i32, 0), out.status);
    try std.testing.expect(out.bytecode.len > 64);
    try std.testing.expectEqualStrings("TSFGR05B", out.bytecode[0..8]);
    try std.testing.expect(out.tmeta.len > 16);
    try std.testing.expect(out.aot_obj.len > 128);
    try std.testing.expect(out.aot_entry_obj.len > 128);
    try std.testing.expect(out.aot_meta.len > 16);

    // Execute the in-memory bytecode directly in the in-process Zig VM
    var meta = try compile_run.parseTmetaExports(alloc, out.tmeta, "main");
    defer meta.deinit();
    const ptypes: ?[]const []const u8 = if (meta.param_types.len > 0) meta.param_types else null;
    const exec = try compile_run.executeBytecodeInProcess(
        alloc,
        std.testing.io,
        out.bytecode,
        "main",
        meta.init_fn_indices,
        meta.entry_fn_idx,
        &.{"20"},
        ptypes,
        10_000,
        false,
        null,
        null,
        null,
    );
    defer alloc.free(exec.result_json);
    try std.testing.expectEqual(@as(u8, 0), exec.exit_code);
    try std.testing.expectEqual(@as(i32, 42), exec.i32_val);
}

test "pkg-tmeta-policy projects ECS components/queries and enforces effectPolicies" {
    const alloc = std.testing.allocator;
    const pkg_tmeta = @import("pkg-tmeta-policy.zig");

    const core_tmeta =
        \\{"components":[{"name":"Velocity"},{"name":"Position"}],"ecsSystems":[{"name":"move","accesses":[{"component":"Velocity","access":"read"},{"component":"Position","access":"write"}]}],"functions":[{"id":"fn:/src/main.ts:tickFrame","name":"tickFrame","effects":["alloc","gc_touch","heap_alloc"]}]}
    ;
    const abi_hash = "sha256:0000000000000000000000000000000000000000000000000000000000000001";
    const env_bytes = try pkg_tmeta.buildCanonicalTmetaEnvelopeFromCoreAlloc(alloc, "ecs_demo", abi_hash, core_tmeta, rt.r04_identity.TARGET_NAME);
    defer alloc.free(env_bytes);

    try rt.r04_protocols.validateTmetaEnvelope(alloc, env_bytes, abi_hash);
    try std.testing.expect(std.mem.indexOf(u8, env_bytes, "\\\"Position\\\",\\\"Velocity\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_bytes, "\\\"name\\\":\\\"move\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_bytes, "\\\"reads\\\":[\\\"Velocity\\\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, env_bytes, "\\\"writes\\\":[\\\"Position\\\"]") != null);

    const mf_json = "{\"effectPolicies\":[{\"entry\":\"tickFrame\",\"forbid\":[\"heap_alloc\"]}]}";
    const mf_parsed = try std.json.parseFromSlice(std.json.Value, alloc, mf_json, .{});
    defer mf_parsed.deinit();
    var policies = try pkg_tmeta.parseEffectPoliciesAlloc(alloc, mf_parsed.value.object);
    defer policies.deinit(alloc);
    try std.testing.expect(policies == .ok);
    const err_opt = try pkg_tmeta.checkEffectPoliciesAlloc(alloc, policies.ok, core_tmeta);
    try std.testing.expect(err_opt != null);
    defer alloc.free(err_opt.?);
    try std.testing.expect(std.mem.indexOf(u8, err_opt.?, "r03-effect-no-alloc") != null);
}

test "bindgen CLI parsing, TS/DTS parser (constants, enums, decorators, 20 host fns), and C++/C codegen" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // CLI args parsing
    const bg_help = try args_mod.parseArgs(a, &.{ "bindgen", "--help" });
    try std.testing.expect(bg_help == .help and bg_help.help.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, args_mod.HELP_TEXT, "bindgen") != null);

    const bg_bad = try args_mod.parseArgs(a, &.{ "bindgen", "--lang", "python", "--input", "a.ts", "--output", "a.h" });
    try std.testing.expect(bg_bad == .usage_error);

    const bg_ok = try args_mod.parseArgs(a, &.{
        "bindgen", "--lang", "cpp", "--input", "host.ts", "--output", "host_bindings.hpp",
        "--namespace", "dong::script", "--class", "DongHostBindings", "--prefix", "dong",
    });
    try std.testing.expect(bg_ok == .bindgen);
    try std.testing.expectEqualStrings("cpp", bg_ok.bindgen.lang);
    try std.testing.expectEqualStrings("dong::script", bg_ok.bindgen.namespace.?);
    try std.testing.expectEqualStrings("DongHostBindings", bg_ok.bindgen.class_name.?);
    try std.testing.expectEqualStrings("dong", bg_ok.bindgen.prefix.?);

    // Full host.ts fixture with comments, decorators, constants, enums, declare functions, and body code
    const src =
        \\// SPDX-License-Identifier: MIT
        \\/* Multi-line comment:
        \\   declare function ignored_in_comment(): void;
        \\*/
        \\export const CMD_DOM_SET_TEXT: u8 = 0x01;
        \\export const NEG_SENTINEL: i32 = -42;
        \\export const SCALE_FACTOR: f32 = 1.5;
        \\export const ENABLE_FAST: bool = true;
        \\export const BIT_MASK: u32 = 0b1010_0101;
        \\export const OCT_PERM: u32 = 0o755;
        \\export enum EventKind {
        \\  Click = 1,
        \\  KeyDown,
        \\  Custom = 0x20,
        \\}
        \\declare function dong_host_get_view(name: string): u32;
        \\declare function dong_host_query_selector_all(viewId: u32, rootId: u64, sel: string, outIds: u64[]): u32;
        \\declare function dong_host_get_str_prop(viewId: u32, nodeId: u64, propKind: u32, key: string): string;
        \\declare function dong_host_measure_text(viewId: u32, text: string, fontSize: f32, maxWidth: f32): Vec2f;
        \\declare function dong_host_flush_cmds(viewId: u32, buf: u8[], byteLen: u32): u32;
        \\declare function dong_host_flush_scratch(viewId: u32, buf: ReadScratchSpan<u8>, byteLen: u32): u32;
        \\declare function dong_host_timer_set(viewId: u32, timerId: u32, delayMs: f64, repeat: bool): void;
        \\
        \\const INTERNAL_ONLY: u32 = 999;
        \\let gCmdBuf: u8[] = [];
        \\@no_alloc
        \\@no_gc
        \\export function hostFlushScratch(viewId: u32, buf: ReadScratchSpan<u8>, byteLen: u32): u32 {
        \\  const s = "declare function fake_in_string(): void;";
        \\  return dong_host_flush_scratch(viewId, buf, byteLen);
        \\}
    ;

    const alloc = std.testing.allocator;
    var spec = switch (try bindgen_mod.parseHostSourceAlloc(alloc, src)) {
        .ok => |s| s,
        .err => |e| {
            alloc.free(e);
            return error.UnexpectedParseError;
        },
    };
    defer spec.deinit();

    try std.testing.expectEqual(@as(usize, 6), spec.consts.len);
    try std.testing.expectEqualStrings("CMD_DOM_SET_TEXT", spec.consts[0].name);
    try std.testing.expectEqualStrings("NEG_SENTINEL", spec.consts[1].name);
    try std.testing.expect(spec.consts[1].is_negative);
    try std.testing.expectEqual(@as(usize, 1), spec.enums.len);
    try std.testing.expectEqual(@as(usize, 3), spec.enums[0].members.len);
    try std.testing.expectEqual(@as(i64, 2), spec.enums[0].members[1].value);
    try std.testing.expectEqual(@as(i64, 0x20), spec.enums[0].members[2].value);
    try std.testing.expectEqual(@as(usize, 7), spec.functions.len);
    try std.testing.expectEqual(bindgen_mod.HostType.vec2f, spec.functions[3].ret);
    try std.testing.expectEqual(bindgen_mod.HostType.arr_u8, spec.functions[4].params[1].ty);
    try std.testing.expectEqual(bindgen_mod.HostType.read_scratch_span_u8, spec.functions[5].params[1].ty);

    // C++ codegen verification
    const cpp = try bindgen_mod.generateCppHeaderAlloc(alloc, &spec, "host.ts", "dong::script", "DongHostBindings");
    defer alloc.free(cpp);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "#include \"tsfg_val_helpers.h\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "namespace dong {") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "namespace script {") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "constexpr uint8_t CMD_DOM_SET_TEXT = 0x01u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "constexpr int32_t NEG_SENTINEL = -42;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "constexpr float SCALE_FACTOR = 1.5f;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "constexpr bool ENABLE_FAST = true;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "constexpr uint32_t BIT_MASK = 0xa5u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "constexpr uint32_t OCT_PERM = 493u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "0b1010") == null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "0o755") == null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "args != nullptr && argc >") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "struct DongHostBindings") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "kFunctionCount = 7u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_engine_get_user_data(eng)") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_string_copy_utf8_lossy") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_alloc_string_utf8") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_scratch_span_bytes") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_byte_array_data") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_array_copy_u8") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_register_host_fn(eng, \"dong_host_flush_scratch\", &trampoline_dong_host_flush_scratch)") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "ignored_in_comment") == null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "fake_in_string") == null);

    // C99 codegen verification
    const c_hdr = try bindgen_mod.generateCHeaderAlloc(alloc, &spec, "host.ts", "dong");
    defer alloc.free(c_hdr);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "typedef struct DongHostVtable") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "typedef struct DongHostContext") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "_g_host_vtable") == null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "dong_register_host_vtable(TsfgEngineHandle eng, DongHostContext* ctx)") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "args != NULL && argc >") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "TSFG_TRAP_OOM") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "0b1010") == null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "0o755") == null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "#define DONG_HOST_FN_COUNT 7u") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "EventKind_Custom = 0x20") != null);
    // Verify string return boxing precedes heap buffer free in C trampoline
    const str_tramp_start = std.mem.indexOf(u8, c_hdr, "dong_trampoline_dong_host_get_str_prop").?;
    const str_tramp = c_hdr[str_tramp_start..];
    const alloc_pos = std.mem.indexOf(u8, str_tramp, "tsfg_rt_alloc_string_utf8").?;
    const free_pos = std.mem.indexOf(u8, str_tramp, "if (p3_hbuf) free(p3_hbuf);").?;
    try std.testing.expect(alloc_pos < free_pos);
}

test "P2 1.1 CLI parser supports --project, --emit tbc,hot-dll/hot-so, --watch, --json-events" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Workspace --project with dual-artifact --emit tbc,hot-dll and --watch --json-events
    const b1 = try args_mod.parseArgs(a, &.{
        "build",
        "--project",
        "workspace/tsfg.project.json",
        "--emit",
        "tbc,hot-dll",
        "--watch",
        "--json-events",
        "--poll-ms",
        "50",
        "--max-events",
        "2",
    });
    try std.testing.expect(b1 == .build);
    try std.testing.expectEqualStrings("workspace/tsfg.project.json", b1.build.project_file.?);
    try std.testing.expectEqualStrings("workspace", b1.build.project_dir);
    try std.testing.expect(b1.build.emit_tbc);
    try std.testing.expect(b1.build.emit_aot);
    try std.testing.expectEqualStrings("hot-dll", b1.build.aot_mode);
    try std.testing.expect(b1.build.watch);
    try std.testing.expect(b1.build.json_events);
    try std.testing.expectEqual(@as(u64, 50), b1.build.poll_ms);
    try std.testing.expectEqual(@as(usize, 2), b1.build.max_events.?);

    // --emit=tbc,hot-so on Linux or Windows
    const b2 = try args_mod.parseArgs(a, &.{ "build", "app/tsfg.project.json", "--emit=tbc,hot-so", "--target", "linux-x86_64-gnu" });
    try std.testing.expect(b2 == .build);
    try std.testing.expectEqualStrings("app/tsfg.project.json", b2.build.project_file.?);
    try std.testing.expect(b2.build.emit_tbc and b2.build.emit_aot);
    try std.testing.expectEqualStrings("hot-so", b2.build.aot_mode);
    try std.testing.expectEqualStrings("linux-x86_64-gnu", b2.build.target);

    // Invalid --emit rejected
    const bad_emit = try args_mod.parseArgs(a, &.{ "build", ".", "--emit", "tbc,bogus" });
    try std.testing.expect(bad_emit == .usage_error);
    const multi_aot = try args_mod.parseArgs(a, &.{ "build", ".", "--emit", "hot-dll,exe" });
    try std.testing.expect(multi_aot == .usage_error);

    // tsfgc aot --emit tbc,hot-so
    const aot_dual = try args_mod.parseArgs(a, &.{ "aot", "main.ts", "--emit", "tbc,hot-so", "--out", "dist/main.so" });
    try std.testing.expect(aot_dual == .aot);
    try std.testing.expect(aot_dual.aot.emit_tbc);
    try std.testing.expectEqualStrings("hot-so", aot_dual.aot.mode);

    // Single-pass dual-emit flag composition
    const flags = aot_mod.buildCoreIrEmitFlags("linux-x86_64-gnu", "hot-dll", "release", false, null, true);
    try std.testing.expect((flags & core_mod.EmitFlags.BYTECODE) != 0);
    try std.testing.expect((flags & core_mod.EmitFlags.TMETA) != 0);
    try std.testing.expect((flags & core_mod.EmitFlags.AOT_OBJ) != 0);
    try std.testing.expect((flags & core_mod.EmitFlags.AOT_ENTRY_OBJ) != 0);
    try std.testing.expect((flags & core_mod.EmitFlags.AOT_ENTRY_HOT) != 0);
    try std.testing.expect((flags & core_mod.EmitFlags.RELEASE_O2) != 0);
    try std.testing.expectEqualStrings("hot-so", aot_mod.effectiveAotMode("linux-x86_64-gnu", "hot-dll"));
    try std.testing.expectEqualStrings("hot-dll", aot_mod.effectiveAotMode("windows-x86_64-msvc", "hot-so"));
}

test "P2 1.1 workspace topological sort handles diamond .tpkg DAGs and rejects cycles" {
    const alloc = std.testing.allocator;

    // Diamond graph: app -> {ui, math}; ui -> core; math -> core (declared via .tpkg path + pkg name + dependsOn)
    const nodes = [_]workspace_build.TopoNodeInput{
        .{
            .name = "app",
            .rel_path = "apps/app",
            .out_tpkg_path = "/ws/apps/app/dist/app.tpkg",
            .dep_pkg_names = &.{"@ws/ui"},
            .dep_pkg_paths = &.{"/ws/packages/math/dist/math.tpkg"},
        },
        .{
            .name = "@ws/ui",
            .rel_path = "packages/ui",
            .out_tpkg_path = "/ws/packages/ui/dist/@ws/ui.tpkg",
            .depends_on = &.{"packages/core"},
        },
        .{
            .name = "math",
            .rel_path = "packages/math",
            .out_tpkg_path = "/ws/packages/math/dist/math.tpkg",
            .dep_pkg_names = &.{"core"},
        },
        .{
            .name = "core",
            .rel_path = "packages/core",
            .out_tpkg_path = "/ws/packages/core/dist/core.tpkg",
        },
    };
    var res = try workspace_build.topoSortWorkspaceNodesAlloc(alloc, &nodes);
    defer res.deinit(alloc);
    try std.testing.expect(res == .ok);
    const ord = res.ok;
    try std.testing.expectEqual(@as(usize, 4), ord.len);
    // core must come first; @ws/ui and math in deterministic lex order; app must come last
    try std.testing.expectEqualStrings("core", nodes[ord[0]].name);
    try std.testing.expectEqualStrings("@ws/ui", nodes[ord[1]].name);
    try std.testing.expectEqualStrings("math", nodes[ord[2]].name);
    try std.testing.expectEqualStrings("app", nodes[ord[3]].name);

    // Cycle detection
    const cyclic = [_]workspace_build.TopoNodeInput{
        .{ .name = "alpha", .rel_path = "a", .dep_pkg_names = &.{"beta"} },
        .{ .name = "beta", .rel_path = "b", .dep_pkg_names = &.{"alpha"} },
    };
    var cyc_res = try workspace_build.topoSortWorkspaceNodesAlloc(alloc, &cyclic);
    defer cyc_res.deinit(alloc);
    try std.testing.expect(cyc_res == .cycle);
    try std.testing.expect(std.mem.indexOf(u8, cyc_res.cycle, "r12-workspace-cycle") != null);
}

test "P3 2.1 bidirectional bindgen --exports parses flat structs and exports for C++20 and C99" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try args_mod.parseArgs(a, &.{
        "bindgen",
        "--lang",
        "cpp",
        "--input",
        "host.ts",
        "--input",
        "events.ts",
        "--output",
        "out.hpp",
        "--namespace",
        "game::ui",
        "--class",
        "GameHostBindings",
        "--exports",
        "--exports-class",
        "GameScriptExports",
        "--exports-prefix",
        "__game_",
    });
    try std.testing.expect(parsed == .bindgen);
    try std.testing.expectEqualStrings("host.ts", parsed.bindgen.input_path);
    try std.testing.expectEqual(@as(usize, 1), parsed.bindgen.extra_inputs.len);
    try std.testing.expectEqualStrings("events.ts", parsed.bindgen.extra_inputs[0]);
    try std.testing.expect(parsed.bindgen.exports);
    try std.testing.expectEqualStrings("GameScriptExports", parsed.bindgen.exports_class.?);
    try std.testing.expectEqualStrings("__game_", parsed.bindgen.exports_prefix.?);

    const alloc = std.testing.allocator;
    const src =
        \\export interface InputEvent {
        \\  targetId: u64;
        \\  x: i32;
        \\  y: i32;
        \\  kind: string;
        \\}
        \\export type Point2D = {
        \\  px: f32;
        \\  py: f32;
        \\};
        \\declare function host_record_event(ev: InputEvent): i32;
        \\export function __game_init(viewId: u32): i32 { return 0; }
        \\export function __game_on_input(ev: InputEvent, scale: f32): string { return ev.kind; }
        \\export function __game_step(dt: f32): Point2D { return { px: dt, py: dt }; }
        \\export function internalHelper(cb: () => void): void {}
    ;

    var spec = switch (try bindgen_mod.parseHostSourceAlloc(alloc, src)) {
        .ok => |s| s,
        .err => |msg| {
            defer alloc.free(msg);
            return error.TestUnexpectedResult;
        },
    };
    defer spec.deinit();

    try std.testing.expectEqual(@as(usize, 2), spec.structs.len);
    try std.testing.expectEqualStrings("InputEvent", spec.structs[0].name);
    try std.testing.expect(spec.structs[0].has_string_field);
    try std.testing.expectEqualStrings("Point2D", spec.structs[1].name);
    try std.testing.expect(!spec.structs[1].has_string_field);
    try std.testing.expectEqual(@as(usize, 1), spec.functions.len);
    try std.testing.expectEqual(bindgen_mod.HostType.value_struct, spec.functions[0].params[0].ty);
    try std.testing.expectEqual(@as(usize, 3), spec.exports.len);

    const cpp = try bindgen_mod.generateCppHeaderWithOptionsAlloc(alloc, &spec, "game.ts", .{
        .namespace = "game::ui",
        .class_name = "GameHostBindings",
        .emit_exports = true,
        .exports_class = "GameScriptExports",
        .exports_prefix = "__game_",
    });
    defer alloc.free(cpp);

    try std.testing.expect(std.mem.indexOf(u8, cpp, "struct InputEvent {") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "std::string_view kind{};") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "struct Point2D {") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "struct GameScriptExports {") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "kExportCount = 3u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_module_find_export(m, \"__game_on_input\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "::tsfg::ScopedShadowFrame tsfg__sf(this->eng, tsfg__args, 2u);") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_alloc_obj(this->eng, 1ULL, 9u, 4u)") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "Point2D __game_step(float dt)") != null);

    const c_hdr = try bindgen_mod.generateCHeaderWithOptionsAlloc(alloc, &spec, "game.ts", .{
        .prefix = "game",
        .emit_exports = true,
        .exports_prefix = "__game_",
    });
    defer alloc.free(c_hdr);

    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "typedef struct InputEvent {") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "typedef struct GameScriptExports {") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "#define GAME_EXPORT_FN_COUNT 3u") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "game_bind_exports(TsfgEngineHandle eng, TsfgModuleHandle mod, GameScriptExports* out)") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "game_call___game_on_input(const GameScriptExports* tsfg__exp, const InputEvent* ev, float scale, char* tsfg__out_buf, size_t tsfg__out_cap, size_t* tsfg__out_len)") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "game_call___game_step(const GameScriptExports* tsfg__exp, float dt, Point2D* tsfg__out_ret)") != null);
}

test "P3 2.1 Wave A regressions: export type lexicographical slots, parser lookahead, readonly field, param collisions, union rejection" {
    const alloc = std.testing.allocator;
    const src =
        \\export type EntityId = u64
        \\export function __tick(obj: ForwardType, mod: i32, exp: i32, and: bool): ForwardRet {
        \\    const x = ev.type;
        \\    return { z: obj.z, a: obj.a + mod + exp };
        \\}
        \\
        \\export type ForwardType = {
        \\    z: f32;
        \\    a: i32;
        \\    m: string;
        \\    readonly: bool;
        \\};
        \\
        \\export type ForwardRet = {
        \\    z: f32;
        \\    a: i32;
        \\};
        \\
        \\export type NotAFlatStruct = { a: i32 } | null;
        \\export type NotAnArrayStruct = { a: i32 }[];
    ;

    var spec = switch (try bindgen_mod.parseHostSourceAlloc(alloc, src)) {
        .ok => |s| s,
        .err => |msg| {
            defer alloc.free(msg);
            return error.TestUnexpectedResult;
        },
    };
    defer spec.deinit();

    // Only ForwardType & ForwardRet are flat value structs; NotAFlatStruct & NotAnArrayStruct are skipped
    try std.testing.expectEqual(@as(usize, 2), spec.structs.len);
    const st = spec.structs[0];
    try std.testing.expectEqualStrings("ForwardType", st.name);
    try std.testing.expect(st.is_type_alias);
    try std.testing.expectEqual(@as(usize, 4), st.fields.len);
    // Lexicographical field order: a(0), m(1), readonly(2), z(3)
    try std.testing.expectEqual(@as(u32, 3), st.fields[0].slot_index); // z
    try std.testing.expectEqual(@as(u32, 0), st.fields[1].slot_index); // a
    try std.testing.expectEqual(@as(u32, 1), st.fields[2].slot_index); // m
    try std.testing.expectEqual(@as(u32, 2), st.fields[3].slot_index); // readonly

    // __tick was NOT swallowed by semicolon-less EntityId or `ev.type`, and resolved forward structs
    try std.testing.expectEqual(@as(usize, 1), spec.exports.len);
    try std.testing.expectEqualStrings("__tick", spec.exports[0].name);
    try std.testing.expectEqual(bindgen_mod.HostType.value_struct, spec.exports[0].ret);

    const cpp = try bindgen_mod.generateCppHeaderWithOptionsAlloc(alloc, &spec, "edge.ts", .{
        .emit_exports = true,
        .exports_prefix = "__",
    });
    defer alloc.free(cpp);
    // C++ alternative operator keyword `and` sanitized to `and_`
    try std.testing.expect(std.mem.indexOf(u8, cpp, "bool and_") != null);
    // ForwardType param uses slot_index 3 for `z` (tag at 1+2*3=7) and ref slot 1 for `m`
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_obj_set_scalar(tsfg__obj, 7u,") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_obj_set_ref(this->eng, tsfg__obj, 1u,") != null);
    // ForwardRet return uses slot_index 1 for `z` (tag at 1+2*1=3) and slot_index 0 for `a` (tag at 1)
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_obj_get_scalar(tsfg__ret_obj, 3u)") != null);
    try std.testing.expect(std.mem.indexOf(u8, cpp, "tsfg_rt_clear_trap_if_idle(this->eng);") != null);
}

test "P2 1.1 Wave A regression: unknown explicit dependsOn fails with r12-workspace-dep-missing" {
    const alloc = std.testing.allocator;
    const nodes = [_]workspace_build.TopoNodeInput{
        .{ .name = "app", .rel_path = "packages/app", .depends_on = &.{"nonexistent-lib"} },
    };
    var res = try workspace_build.topoSortWorkspaceNodesAlloc(alloc, &nodes);
    defer res.deinit(alloc);
    switch (res) {
        .ok => return error.TestUnexpectedResult,
        .cycle => |msg| {
            try std.testing.expect(std.mem.indexOf(u8, msg, "r12-workspace-dep-missing") != null);
        },
    }
}

test "S9 CLI args: optimize-tbc subcommand and run --collect-profile / --emit-profile / --pgo-profile flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const opt_cmd = try args_mod.parseArgs(a, &.{
        "optimize-tbc", "in.tbc", "--profile", "in.tprof", "-o", "out.tbc", "--min-hot-count", "8", "--json",
    });
    switch (opt_cmd) {
        .optimize_tbc => |o| {
            try std.testing.expectEqualStrings("in.tbc", o.input_tbc);
            try std.testing.expectEqualStrings("in.tprof", o.profile_path);
            try std.testing.expectEqualStrings("out.tbc", o.out_path);
            try std.testing.expectEqual(@as(u64, 8), o.min_hot_count);
            try std.testing.expect(o.json);
            try std.testing.expect(!o.allow_stale_profile);
        },
        else => return error.TestUnexpectedResult,
    }

    const run_cmd = try args_mod.parseArgs(a, &.{
        "run", "app.tbc", "--entry", "tick", "--collect-profile=run.tprof", "--pgo-profile", "prev.tprof",
    });
    switch (run_cmd) {
        .run => |r| {
            try std.testing.expectEqualStrings("app.tbc", r.input_file);
            try std.testing.expectEqualStrings("tick", r.entry);
            try std.testing.expectEqualStrings("run.tprof", r.emit_profile.?);
            try std.testing.expectEqualStrings("prev.tprof", r.pgo_profile.?);
        },
        else => return error.TestUnexpectedResult,
    }

    const run_emit_cmd = try args_mod.parseArgs(a, &.{
        "run", "app.tbc", "--emit-profile", "cap.tprof",
    });
    switch (run_emit_cmd) {
        .run => |r| try std.testing.expectEqualStrings("cap.tprof", r.emit_profile.?),
        else => return error.TestUnexpectedResult,
    }
}

test "wasm32-web CLI args: --target=/--mode= validation and --run rejection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Valid = forms in aot and build
    const aot_ok = try args_mod.parseArgs(a, &.{
        "aot", "app.ts", "--target=wasm32-web", "--mode=hot-wasm", "--web-threading=shared",
    });
    try std.testing.expect(aot_ok == .aot);
    try std.testing.expectEqualStrings("wasm32-web", aot_ok.aot.target);
    try std.testing.expectEqualStrings("hot-wasm", aot_ok.aot.mode);
    try std.testing.expectEqualStrings("shared", aot_ok.aot.web_threading);

    const build_ok = try args_mod.parseArgs(a, &.{
        "build", ".", "--target=wasm32-web", "--mode=wasm", "--web-threading=single",
    });
    try std.testing.expect(build_ok == .build);
    try std.testing.expectEqualStrings("wasm32-web", build_ok.build.target);
    try std.testing.expectEqualStrings("wasm", build_ok.build.aot_mode);
    try std.testing.expectEqualStrings("single", build_ok.build.web_threading);

    // Reject --run with --target wasm32-web
    const aot_run_wasm = try args_mod.parseArgs(a, &.{
        "aot", "app.ts", "--target", "wasm32-web", "--run",
    });
    try std.testing.expect(aot_run_wasm == .usage_error);

    // Reject invalid --target and --mode at parse time
    const bad_aot_target = try args_mod.parseArgs(a, &.{ "aot", "app.ts", "--target=bogus" });
    try std.testing.expect(bad_aot_target == .usage_error);
    const bad_aot_mode = try args_mod.parseArgs(a, &.{ "aot", "app.ts", "--mode=bogus" });
    try std.testing.expect(bad_aot_mode == .usage_error);
    const bad_build_target = try args_mod.parseArgs(a, &.{ "build", ".", "--target=bogus" });
    try std.testing.expect(bad_build_target == .usage_error);
    const bad_build_mode = try args_mod.parseArgs(a, &.{ "build", ".", "--mode=bogus" });
    try std.testing.expect(bad_build_mode == .usage_error);
}

test "wasm32-web emit flags, variant paths, ABI spec, cache keys, and static runtime resolution" {
    const alloc = std.testing.allocator;
    const ws_cache = @import("workspace-cache.zig");

    // Emit flags: WASM_PIC (1<<13) for hot-wasm and WASM_ATOMICS (1<<14) for shared
    const hot_shared = aot_mod.buildCoreIrEmitFlagsWithThreading("wasm32-web", "hot-wasm", "release", false, null, false, "shared");
    try std.testing.expect((hot_shared & core_mod.EmitFlags.WASM_PIC) != 0);
    try std.testing.expect((hot_shared & core_mod.EmitFlags.WASM_ATOMICS) != 0);

    const main_single = aot_mod.buildCoreIrEmitFlagsWithThreading("wasm32-web", "wasm", "release", false, null, false, "single");
    try std.testing.expect((main_single & core_mod.EmitFlags.WASM_PIC) == 0);
    try std.testing.expect((main_single & core_mod.EmitFlags.WASM_ATOMICS) == 0);

    const main_shared = aot_mod.buildCoreIrEmitFlagsWithThreading("wasm32-web", "wasm", "release", false, null, false, "shared");
    try std.testing.expect((main_shared & core_mod.EmitFlags.WASM_PIC) == 0);
    try std.testing.expect((main_shared & core_mod.EmitFlags.WASM_ATOMICS) != 0);

    // Variant path derivation without doubling
    const p1 = try aot_mod.deriveWebVariantPathAlloc(alloc, "dist/app.wasm", "single");
    defer alloc.free(p1);
    try std.testing.expectEqualStrings("dist/app.single.wasm", p1);
    const p2 = try aot_mod.deriveWebVariantPathAlloc(alloc, "dist/app.patch.wasm", "shared");
    defer alloc.free(p2);
    try std.testing.expectEqualStrings("dist/app.shared.patch.wasm", p2);
    const p3 = try aot_mod.deriveWebVariantPathAlloc(alloc, "dist/app.single.wasm", "single");
    defer alloc.free(p3);
    try std.testing.expectEqualStrings("dist/app.single.wasm", p3);

    // Linux ABI calling convention matches contracts/abi.schema.json (`sysv_c`)
    try std.testing.expectEqualStrings("sysv_c", (try pkg_mod.resolveTargetAbiSpec("linux-x86_64-gnu")).calling_convention);
    try std.testing.expectEqualStrings("wasm32_c", (try pkg_mod.resolveTargetAbiSpec("wasm32-web")).calling_convention);
    try std.testing.expectError(error.UnsupportedTarget, pkg_mod.resolveTargetAbiSpec("unknown-triple-xyz"));

    // Workspace cache key distinguishes wasm32-web threading modes and targets
    const k_single = try ws_cache.computeBuildKeyWithThreadingAlloc(alloc, "{}", "full", "aot", "", true, true, "wasm32-web", "wasm", "release", "single", &.{}, &.{});
    defer alloc.free(k_single.prefixed);
    const k_shared = try ws_cache.computeBuildKeyWithThreadingAlloc(alloc, "{}", "full", "aot", "", true, true, "wasm32-web", "wasm", "release", "shared", &.{}, &.{});
    defer alloc.free(k_shared.prefixed);
    const k_auto = try ws_cache.computeBuildKeyWithThreadingAlloc(alloc, "{}", "full", "aot", "", true, true, "wasm32-web", "wasm", "release", "auto", &.{}, &.{});
    defer alloc.free(k_auto.prefixed);
    try std.testing.expect(!std.mem.eql(u8, k_single.prefixed, k_shared.prefixed));
    try std.testing.expect(!std.mem.eql(u8, k_single.prefixed, k_auto.prefixed));
    try std.testing.expect(!std.mem.eql(u8, k_shared.prefixed, k_auto.prefixed));

    // resolveRuntimeStaticLibAlloc distinguishes single vs shared archives
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.testing.io;
    const tmp_abs = try std.fs.path.join(alloc, &.{ ".zig-cache", "tmp", &tmp_dir.sub_path });
    defer alloc.free(tmp_abs);
    const single_dir = try std.fs.path.join(alloc, &.{ tmp_abs, "lib", "wasm32-web-single" });
    defer alloc.free(single_dir);
    const shared_dir = try std.fs.path.join(alloc, &.{ tmp_abs, "lib", "wasm32-web-shared" });
    defer alloc.free(shared_dir);
    try std.Io.Dir.cwd().createDirPath(io, single_dir);
    try std.Io.Dir.cwd().createDirPath(io, shared_dir);
    const single_lib = try std.fs.path.join(alloc, &.{ single_dir, "libtsfg_runtime.a" });
    defer alloc.free(single_lib);
    const shared_lib = try std.fs.path.join(alloc, &.{ shared_dir, "libtsfg_runtime.a" });
    defer alloc.free(shared_lib);
    try ju.writeFileBytes(io, single_lib, "!<arch>\n");
    try ju.writeFileBytes(io, shared_lib, "!<arch>\n");

    const sdk = paths.SdkPaths{
        .allocator = alloc,
        .io = io,
        .exe_dir = try alloc.dupe(u8, tmp_abs),
        .sdk_root = try alloc.dupe(u8, tmp_abs),
        .aot_toolchain_dir = null,
        .repo_root = null,
        .closure_dir = null,
    };
    defer {
        alloc.free(sdk.exe_dir);
        alloc.free(sdk.sdk_root);
    }
    const got_single = (try sdk.resolveRuntimeStaticLibAlloc("wasm32-web", "single")).?;
    defer alloc.free(got_single);
    const got_shared = (try sdk.resolveRuntimeStaticLibAlloc("wasm32-web", "shared")).?;
    defer alloc.free(got_shared);
    try std.testing.expect(std.mem.indexOf(u8, got_single, "wasm32-web-single") != null);
    try std.testing.expect(std.mem.indexOf(u8, got_shared, "wasm32-web-shared") != null);
}

test "static-obj CLI args, validation, and STATIC_MODULE emit flags for native and wasm32-web" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ok_linux = try args_mod.parseArgs(a, &.{
        "aot", "mod_alpha.ts", "--target", "linux-x86_64-gnu", "--mode", "static-obj", "--static-module", "mod_alpha", "--profile", "release-patchable", "--out", "mod_alpha.o",
    });
    try std.testing.expect(ok_linux == .aot);
    try std.testing.expectEqualStrings("static-obj", ok_linux.aot.mode);
    try std.testing.expectEqualStrings("mod_alpha", ok_linux.aot.static_module.?);
    try std.testing.expectEqualStrings("release-patchable", ok_linux.aot.profile);

    const ok_wasm = try args_mod.parseArgs(a, &.{
        "aot", "mod_beta.ts", "--target=wasm32-web", "--web-threading=single", "--mode=static-obj", "--static-module=mod_beta",
    });
    try std.testing.expect(ok_wasm == .aot);
    try std.testing.expectEqualStrings("wasm32-web", ok_wasm.aot.target);
    try std.testing.expectEqualStrings("static-obj", ok_wasm.aot.mode);
    try std.testing.expectEqualStrings("mod_beta", ok_wasm.aot.static_module.?);

    // Reject --static-module without --mode static-obj, invalid C-identifier slugs, and --run with --mode static-obj
    const bad_combo = try args_mod.parseArgs(a, &.{ "aot", "a.ts", "--mode", "exe", "--static-module", "foo" });
    try std.testing.expect(bad_combo == .usage_error);
    const bad_run = try args_mod.parseArgs(a, &.{ "aot", "a.ts", "--mode", "static-obj", "--static-module", "foo", "--run" });
    try std.testing.expect(bad_run == .usage_error);
    for ([_][]const u8{ "", "tsfg-counter", "---", "123", "___", "a.b" }) |bad_slug| {
        const bad_res = try args_mod.parseArgs(a, &.{ "aot", "a.ts", "--mode", "static-obj", "--static-module", bad_slug });
        try std.testing.expect(bad_res == .usage_error);
    }

    // sanitizeStaticSlugAlloc matches C++ sanitizeStaticModuleSlug identically
    const s1 = try aot_mod.sanitizeStaticSlugAlloc(std.testing.allocator, "tsfg-counter");
    defer std.testing.allocator.free(s1);
    try std.testing.expectEqualStrings("tsfg_counter", s1);
    const s2 = try aot_mod.sanitizeStaticSlugAlloc(std.testing.allocator, "123app");
    defer std.testing.allocator.free(s2);
    try std.testing.expectEqualStrings("m123app", s2);
    const s3 = try aot_mod.sanitizeStaticSlugAlloc(std.testing.allocator, "---");
    defer std.testing.allocator.free(s3);
    try std.testing.expectEqualStrings("module", s3);

    // Emit flags: STATIC_MODULE set, AOT_ENTRY_OBJ unset, WASM_PIC unset
    const flags_linux = aot_mod.buildCoreIrEmitFlagsWithThreading("linux-x86_64-gnu", "static-obj", "release-patchable", false, null, false, "single");
    try std.testing.expect((flags_linux & core_mod.EmitFlags.STATIC_MODULE) != 0);
    try std.testing.expect((flags_linux & core_mod.EmitFlags.AOT_OBJ) != 0);
    try std.testing.expect((flags_linux & core_mod.EmitFlags.AOT_ENTRY_OBJ) == 0);
    try std.testing.expectEqualStrings("static-obj", aot_mod.effectiveAotMode("linux-x86_64-gnu", "static-obj"));
    try std.testing.expectEqualStrings("o", aot_mod.aotOutputExt("linux-x86_64-gnu", "static-obj"));
    try std.testing.expectEqualStrings("obj", aot_mod.aotOutputExt("windows-x86_64-msvc", "static-obj"));

    const flags_wasm_single = aot_mod.buildCoreIrEmitFlagsWithThreading("wasm32-web", "static-obj", "release-patchable", false, null, false, "single");
    try std.testing.expect((flags_wasm_single & core_mod.EmitFlags.STATIC_MODULE) != 0);
    try std.testing.expect((flags_wasm_single & core_mod.EmitFlags.AOT_ENTRY_OBJ) == 0);
    try std.testing.expect((flags_wasm_single & core_mod.EmitFlags.WASM_PIC) == 0);
    try std.testing.expect((flags_wasm_single & core_mod.EmitFlags.WASM_ATOMICS) == 0);
    try std.testing.expectEqualStrings("static-obj", aot_mod.effectiveAotMode("wasm32-web", "static-obj"));
    try std.testing.expectEqualStrings("o", aot_mod.aotOutputExt("wasm32-web", "static-obj"));

    const flags_wasm_shared = aot_mod.buildCoreIrEmitFlagsWithThreading("wasm32-web", "static-obj", "release-patchable", false, null, false, "shared");
    try std.testing.expect((flags_wasm_shared & core_mod.EmitFlags.STATIC_MODULE) != 0);
    try std.testing.expect((flags_wasm_shared & core_mod.EmitFlags.WASM_ATOMICS) != 0);

    // P1 #8: @scope/pkg normalizes consistently between sanitizeStaticSlugAlloc and sanitizeArtifactStemAlloc
    const ws_manifest = @import("workspace-manifest.zig");
    const s_scope = try aot_mod.sanitizeStaticSlugAlloc(std.testing.allocator, "@dong/counter");
    defer std.testing.allocator.free(s_scope);
    const stem_scope = try ws_manifest.sanitizeArtifactStemAlloc(std.testing.allocator, "@dong/counter");
    defer std.testing.allocator.free(stem_scope);
    try std.testing.expectEqualStrings("dong_counter", s_scope);
    try std.testing.expectEqualStrings(stem_scope, s_scope);

    // P2 #12: HELP_TEXT and usage errors document static-obj and --static-module
    try std.testing.expect(std.mem.indexOf(u8, args_mod.HELP_TEXT, "static-obj") != null);
    try std.testing.expect(std.mem.indexOf(u8, args_mod.HELP_TEXT, "--static-module") != null);
    const bad_emit = try args_mod.parseArgs(a, &.{ "build", "--emit", "bogus" });
    try std.testing.expect(bad_emit == .usage_error);
    try std.testing.expect(std.mem.indexOf(u8, bad_emit.usage_error, "static-obj") != null);
    const bad_mode = try args_mod.parseArgs(a, &.{ "build", "--mode", "bogus" });
    try std.testing.expect(bad_mode == .usage_error);
    try std.testing.expect(std.mem.indexOf(u8, bad_mode.usage_error, "static-obj") != null);
}

test "workspace static-obj staticModule override, collision rejection, JSON output, and cache key salt" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const ws_manifest = @import("workspace-manifest.zig");
    const ws_cache = @import("workspace-cache.zig");

    // 1. parseManifestStaticModule validation
    const ok_p = try std.json.parseFromSlice(std.json.Value, alloc, "{\"staticModule\":\"ui_hud_alt\"}", .{});
    defer ok_p.deinit();
    try std.testing.expectEqualStrings("ui_hud_alt", (try ws_manifest.parseManifestStaticModule(ok_p.value.object)).?);

    const bad_p = try std.json.parseFromSlice(std.json.Value, alloc, "{\"staticModule\":\"ui-hud\"}", .{});
    defer bad_p.deinit();
    try std.testing.expectError(error.InvalidStaticModule, ws_manifest.parseManifestStaticModule(bad_p.value.object));

    // 2. Build key includes staticModule slug
    const k1 = try ws_cache.computeBuildKeyWithStaticSlugAlloc(alloc, "{}", "full", "aot", "", false, true, "linux-x86_64-gnu", "static-obj", "release-patchable", "single", "slug_a", &.{}, &.{});
    defer alloc.free(k1.prefixed);
    const k2 = try ws_cache.computeBuildKeyWithStaticSlugAlloc(alloc, "{}", "full", "aot", "", false, true, "linux-x86_64-gnu", "static-obj", "release-patchable", "single", "slug_b", &.{}, &.{});
    defer alloc.free(k2.prefixed);
    try std.testing.expect(!std.mem.eql(u8, k1.prefixed, k2.prefixed));

    // 3. TargetBuildOutcome JSON emits "staticModule"
    var outcome = ws_manifest.TargetBuildOutcome{
        .allocator = alloc,
        .name = try alloc.dupe(u8, "@dong/counter"),
        .project_dir = try alloc.dupe(u8, "/tmp/counter"),
        .build_key = try alloc.dupe(u8, "sha256:abc"),
        .output_digest = try alloc.dupe(u8, "sha256:def"),
        .reflection_mode = try alloc.dupe(u8, "full"),
        .execution_tier = try alloc.dupe(u8, "aot"),
        .aot_profile = try alloc.dupe(u8, "release-patchable"),
        .static_module = try alloc.dupe(u8, "dong_counter"),
    };
    defer outcome.deinit();
    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(alloc);
    try ws_manifest.appendSingleProjectSummaryJson(&json_buf, alloc, &outcome, false);
    try std.testing.expect(std.mem.indexOf(u8, json_buf.items, "\"staticModule\":\"dong_counter\"") != null);

    // 4. Workspace collision detection: inline targets `ui-hud` + `ui_hud` collide unless disambiguated via staticModule
    const dup_ws_json =
        \\{"targets":[
        \\  {"name":"ui-hud","entryFile":"a.ts","aotMode":"static-obj"},
        \\  {"name":"ui_hud","entryFile":"b.ts","aotMode":"static-obj"}
        \\]}
    ;
    const dup_parsed = try std.json.parseFromSlice(std.json.Value, alloc, dup_ws_json, .{});
    defer dup_parsed.deinit();
    const b_opts = args_mod.BuildOpts{ .emit_aot = true, .aot_mode = "static-obj", .target = "linux-x86_64-gnu" };
    try std.testing.expectError(
        error.DuplicateStaticModuleSlug,
        ws_manifest.loadWorkspaceTargetsAlloc(alloc, io, "/tmp/ws", "/tmp/ws/tsfg.project.json", dup_parsed.value.object, b_opts),
    );

    const ok_ws_json =
        \\{"targets":[
        \\  {"name":"ui-hud","entryFile":"a.ts","aotMode":"static-obj","staticModule":"ui_hud_primary"},
        \\  {"name":"ui_hud","entryFile":"b.ts","aotMode":"static-obj"}
        \\]}
    ;
    const ok_parsed = try std.json.parseFromSlice(std.json.Value, alloc, ok_ws_json, .{});
    defer ok_parsed.deinit();
    const ws_targets = (try ws_manifest.loadWorkspaceTargetsAlloc(alloc, io, "/tmp/ws", "/tmp/ws/tsfg.project.json", ok_parsed.value.object, b_opts)).?;
    defer {
        for (ws_targets) |*t| t.deinit(alloc);
        alloc.free(ws_targets);
    }
    try std.testing.expectEqual(@as(usize, 2), ws_targets.len);
    try std.testing.expectEqualStrings("ui_hud_primary", ws_targets[0].static_module.?);
    try std.testing.expect(ws_targets[1].static_module == null);
}

test "ARM64/macOS/Android/iOS target aliases, triples, modes, iOS fail-closed compliance, and paths" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const ws_manifest = @import("workspace-manifest.zig");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Canonical target normalization & triples (including all unified aliases)
    try std.testing.expectEqualStrings("linux-aarch64-gnu", args_mod.normalizeTargetName("linux-arm64").?);
    try std.testing.expectEqualStrings("linux-aarch64-gnu", args_mod.normalizeTargetName("linux-aarch64-gnu").?);
    try std.testing.expectEqualStrings("linux-aarch64-musl", args_mod.normalizeTargetName("linux-aarch64-musl").?);
    try std.testing.expectEqualStrings("ohos-arm64", args_mod.normalizeTargetName("ohos-arm64").?);
    try std.testing.expectEqualStrings("windows-x86_64-msvc", args_mod.normalizeTargetName("windows-x64").?);
    try std.testing.expectEqualStrings("macos-arm64", args_mod.normalizeTargetName("aarch64-apple-darwin").?);
    try std.testing.expectEqualStrings("macos-arm64", args_mod.normalizeTargetName("arm64-apple-darwin").?);
    try std.testing.expectEqualStrings("android-arm64", args_mod.normalizeTargetName("aarch64-linux-android").?);
    try std.testing.expectEqualStrings("android-arm64", args_mod.normalizeTargetName("aarch64-linux-android28").?);
    try std.testing.expectEqualStrings("android-arm64", args_mod.normalizeTargetName("aarch64-linux-android35").?);
    try std.testing.expectEqualStrings("ios-arm64", args_mod.normalizeTargetName("aarch64-apple-ios").?);
    try std.testing.expectEqualStrings("ios-arm64", args_mod.normalizeTargetName("arm64-apple-ios16.0").?);
    try std.testing.expectEqualStrings("ios-arm64-sim", args_mod.normalizeTargetName("aarch64-apple-ios-simulator").?);
    try std.testing.expectEqualStrings("ios-arm64-sim", args_mod.normalizeTargetName("arm64-apple-ios16.0-simulator").?);
    try std.testing.expectEqualStrings("ios-arm64-sim", args_mod.normalizeTargetName("ios-arm64-simulator").?);
    try std.testing.expect(args_mod.normalizeTargetName("totally-unknown-target") == null);

    try std.testing.expectEqualStrings("aarch64-unknown-linux-gnu", try aot_mod.targetToTriple("linux-arm64"));
    try std.testing.expectEqualStrings("aarch64-unknown-linux-musl", try aot_mod.targetToTriple("linux-aarch64-musl"));
    try std.testing.expectEqualStrings("aarch64-linux-ohos", try aot_mod.targetToTriple("ohos-arm64"));
    try std.testing.expectEqualStrings("aarch64-apple-macosx13.0.0", try aot_mod.targetToTriple("macos-arm64"));
    try std.testing.expectEqualStrings("aarch64-linux-android24", try aot_mod.targetToTriple("android-arm64"));
    try std.testing.expectEqualStrings("aarch64-apple-ios16.0", try aot_mod.targetToTriple("ios-arm64"));
    try std.testing.expectEqualStrings("aarch64-apple-ios16.0-simulator", try aot_mod.targetToTriple("ios-arm64-sim"));

    // 2. Mode normalization and output paths (including macOS watch epoch paths & cache key isolation)
    try std.testing.expectEqualStrings("hot-so", aot_mod.effectiveAotMode("linux-aarch64-gnu", "hot-dll"));
    try std.testing.expectEqualStrings("hot-so", aot_mod.effectiveAotMode("android-arm64", "hot-so"));
    try std.testing.expectEqualStrings("hot-dylib", aot_mod.effectiveAotMode("macos-arm64", "hot-so"));
    try std.testing.expectEqualStrings("hot-dylib", aot_mod.effectiveAotMode("macos-arm64", "hot-dll"));
    try std.testing.expectEqualStrings("dylib", aot_mod.effectiveAotMode("macos-arm64", "so"));
    try std.testing.expectEqualStrings("dylib", aot_mod.aotOutputExt("macos-arm64", "hot-dylib"));
    try std.testing.expectEqualStrings("o", aot_mod.aotOutputExt("macos-arm64", "static-obj"));
    try std.testing.expectEqualStrings("o", aot_mod.aotOutputExt("ios-arm64", "static-obj"));
    try std.testing.expectEqualStrings("o", aot_mod.aotOutputExt("ios-arm64-sim", "static-obj"));

    const mac_out = try ws_manifest.buildAotOutputPathWithEpochAlloc(alloc, "/out", "game_hud", "macos-arm64", "hot-dylib", 0);
    defer alloc.free(mac_out);
    try std.testing.expectEqualStrings("/out/libgame_hud.dylib", mac_out);
    const mac_watch_out = try ws_manifest.buildAotOutputPathWithEpochAlloc(alloc, "/out", "game_hud", "macos-arm64", "hot-dylib", 3);
    defer alloc.free(mac_watch_out);
    try std.testing.expectEqualStrings("/out/libgame_hud.3.dylib", mac_watch_out);

    const ws_cache = @import("workspace-cache.zig");
    const k_mac_rel = try ws_cache.computeBuildKeyFullAlloc(alloc, "{}", "full", "aot", "", true, true, "macos-arm64", "hot-dylib", "release-patchable", "auto", null, "libgame_hud.dylib", &.{}, &.{});
    defer alloc.free(k_mac_rel.prefixed);
    const k_mac_w2 = try ws_cache.computeBuildKeyFullAlloc(alloc, "{}", "full", "aot", "", true, true, "macos-arm64", "hot-dylib", "release-patchable", "auto", null, "libgame_hud.2.dylib", &.{}, &.{});
    defer alloc.free(k_mac_w2.prefixed);
    try std.testing.expect(!std.mem.eql(u8, k_mac_rel.prefixed, k_mac_w2.prefixed));

    // 3. CLI parsing accepts ARM64 aliases, pkg --target, --profile=<val>, and fails closed for disallowed iOS modes & --fast-dev --profile lto
    const aot_arm64 = try args_mod.parseArgs(a, &.{ "aot", "app.ts", "--target", "linux-arm64", "--mode", "hot-so" });
    try std.testing.expect(aot_arm64 == .aot);
    try std.testing.expectEqualStrings("linux-aarch64-gnu", aot_arm64.aot.target);

    const aot_mac = try args_mod.parseArgs(a, &.{ "aot", "app.ts", "--target", "arm64-apple-darwin", "--mode", "hot-dylib", "--profile=release-lto" });
    try std.testing.expect(aot_mac == .aot);
    try std.testing.expectEqualStrings("macos-arm64", aot_mac.aot.target);
    try std.testing.expectEqualStrings("hot-dylib", aot_mac.aot.mode);
    try std.testing.expectEqualStrings("release-lto", aot_mac.aot.profile);

    const bld_prof_eq = try args_mod.parseArgs(a, &.{ "build", "proj", "--profile=release-lto" });
    try std.testing.expect(bld_prof_eq == .build);
    try std.testing.expectEqualStrings("release-lto", bld_prof_eq.build.profile);

    const pkg_arm64 = try args_mod.parseArgs(a, &.{ "pkg", "pack", "proj", "--target", "linux-arm64" });
    try std.testing.expect(pkg_arm64 == .pkg);
    try std.testing.expectEqualStrings("linux-aarch64-gnu", pkg_arm64.pkg.build_target);

    const fast_lto = try args_mod.parseArgs(a, &.{ "aot", "app.ts", "--fast-dev", "--profile", "lto", "--mode", "obj" });
    try std.testing.expect(fast_lto == .usage_error);
    const fast_lto_eq = try args_mod.parseArgs(a, &.{ "aot", "app.ts", "--fast-dev", "--profile=lto", "--mode", "obj" });
    try std.testing.expect(fast_lto_eq == .usage_error);

    const aot_ios_ok = try args_mod.parseArgs(a, &.{ "aot", "app.ts", "--target", "ios-arm64", "--mode", "static-obj", "--static-module", "hud_mod" });
    try std.testing.expect(aot_ios_ok == .aot);
    try std.testing.expectEqualStrings("ios-arm64", aot_ios_ok.aot.target);

    const aot_iossim_ok = try args_mod.parseArgs(a, &.{ "aot", "app.ts", "--target", "ios-arm64-sim", "--mode", "static-obj" });
    try std.testing.expect(aot_iossim_ok == .aot);

    for ([_][]const u8{ "ios-arm64", "ios-arm64-sim", "arm64-apple-ios16.0", "arm64-apple-ios16.0-simulator" }) |ios_t| {
        for ([_][]const u8{ "hot-dylib", "hot-so", "hot-dll", "dylib", "so", "dll", "exe" }) |bad_m| {
            const rej = try args_mod.parseArgs(a, &.{ "aot", "app.ts", "--target", ios_t, "--mode", bad_m });
            try std.testing.expect(rej == .usage_error);
            try std.testing.expect(std.mem.indexOf(u8, rej.usage_error, "App Store compliance") != null);

            // Even without --emit / --aot, explicit --mode on iOS build must fail closed!
            const bld_rej = try args_mod.parseArgs(a, &.{ "build", "proj", "--target", ios_t, "--mode", bad_m });
            try std.testing.expect(bld_rej == .usage_error);
            try std.testing.expect(std.mem.indexOf(u8, bld_rej.usage_error, "App Store compliance") != null);
        }
    }

    // Upfront workspace validation rejects iOS violation before building any earlier target
    const ios_ws_json =
        \\{"targets":[
        \\  {"name":"ok_mod","entryFile":"a.ts","emit":["tbc","static-obj"]},
        \\  {"name":"bad_mod","entryFile":"b.ts","emit":["tbc","hot-dylib"]}
        \\]}
    ;
    const ios_ws_parsed = try std.json.parseFromSlice(std.json.Value, alloc, ios_ws_json, .{});
    defer ios_ws_parsed.deinit();
    try std.testing.expectError(
        error.IosDynamicCodeForbidden,
        ws_manifest.loadWorkspaceTargetsAlloc(alloc, io, "/tmp/ws", "/tmp/ws/tsfg.project.json", ios_ws_parsed.value.object, .{ .target = "ios-arm64" }),
    );

    // 4. ABI specs match LLVM 22.1.6 DataLayouts & calling conventions (including full-triple aliases)
    const linux_arm_abi = try pkg_mod.resolveTargetAbiSpec("linux-aarch64-gnu");
    try std.testing.expectEqualStrings("aapcs64_c", linux_arm_abi.calling_convention);
    try std.testing.expect(std.mem.startsWith(u8, linux_arm_abi.llvm_data_layout, "e-m:e-"));
    const linux_arm_triple_abi = try pkg_mod.resolveTargetAbiSpec("aarch64-unknown-linux-gnu");
    try std.testing.expectEqualStrings("linux-aarch64-gnu", linux_arm_triple_abi.target);
    try std.testing.expectEqualStrings("aapcs64_c", linux_arm_triple_abi.calling_convention);
    const mac_arm_abi = try pkg_mod.resolveTargetAbiSpec("aarch64-apple-macosx13.0.0");
    try std.testing.expectEqualStrings("macos-arm64", mac_arm_abi.target);
    try std.testing.expectEqualStrings("darwin_arm64_c", mac_arm_abi.calling_convention);
    try std.testing.expect(std.mem.startsWith(u8, mac_arm_abi.llvm_data_layout, "e-m:o-"));

    // 5. paths.zig normalizes raw triples in targetRuntimeMatrixSlug & resolves ld64.lld + runtime-targets
    try std.testing.expectEqualStrings("macos-arm64", paths.SdkPaths.targetRuntimeMatrixSlug("aarch64-apple-macosx13.0.0", null));
    try std.testing.expectEqualStrings("ios-arm64-sim", paths.SdkPaths.targetRuntimeMatrixSlug("arm64-apple-ios16.0-simulator", null));
    try std.testing.expectEqualStrings("android-arm64", paths.SdkPaths.targetRuntimeMatrixSlug("aarch64-linux-android35", null));

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const tmp_abs = try std.fs.path.join(alloc, &.{ ".zig-cache", "tmp", &tmp_dir.sub_path });
    defer alloc.free(tmp_abs);
    const ld64_path = try std.fs.path.join(alloc, &.{ tmp_abs, "tc", "toolchain", "llvm", "bin", "ld64.lld" ++ paths.EXE_EXT });
    defer alloc.free(ld64_path);
    try ju.writeFileBytes(io, ld64_path, "stub");
    const arm_rt_path = try std.fs.path.join(alloc, &.{ tmp_abs, "sdk", "runtime-targets", "lib", "linux-arm64", "libtsfg_runtime.a" });
    defer alloc.free(arm_rt_path);
    try ju.writeFileBytes(io, arm_rt_path, "!<arch>\n");

    const sdk = paths.SdkPaths{
        .allocator = alloc,
        .io = io,
        .exe_dir = try std.fs.path.join(alloc, &.{ tmp_abs, "sdk", "bin" }),
        .sdk_root = try std.fs.path.join(alloc, &.{ tmp_abs, "sdk" }),
        .aot_toolchain_dir = try std.fs.path.join(alloc, &.{ tmp_abs, "tc" }),
        .repo_root = null,
        .closure_dir = null,
    };
    defer {
        alloc.free(sdk.exe_dir);
        alloc.free(sdk.sdk_root);
        alloc.free(sdk.aot_toolchain_dir.?);
    }
    const got_ld64 = try sdk.resolveLd64LldExeAlloc();
    defer alloc.free(got_ld64);
    try std.testing.expect(std.mem.endsWith(u8, got_ld64, "ld64.lld" ++ paths.EXE_EXT));
    const got_arm_rt = (try sdk.resolveRuntimeStaticLibAlloc("linux-aarch64-gnu", null)).?;
    defer alloc.free(got_arm_rt);
    try std.testing.expect(std.mem.indexOf(u8, got_arm_rt, "linux-arm64") != null);
}

test "cmd-release-audit: Mach-O 64 (CS_SuperBlob + CS_CodeDirectory, upward/lazy dylib, name_off>=24) and ELF64 (PT_DYNAMIC stripped, unconditional bounds, % p_align)" {
    const alloc = std.testing.allocator;

    // Build synthetic Mach-O 64 arm64 dylib with LC_BUILD_VERSION (MACOS=1, 13.0 / 14.0) + valid CS_SuperBlob + CS_CodeDirectory
    // SuperBlob at offset 96: 12-byte header + 8-byte BlobIndex + 44-byte CodeDirectory = 64 bytes (96..160)
    var macho_buf: [256]u8 = @splat(0);
    std.mem.writeInt(u32, macho_buf[0..4], audit_mod.MH_MAGIC_64, .little);
    std.mem.writeInt(u32, macho_buf[4..8], audit_mod.CPU_TYPE_ARM64, .little);
    std.mem.writeInt(u32, macho_buf[12..16], audit_mod.MH_DYLIB, .little);
    std.mem.writeInt(u32, macho_buf[16..20], 2, .little); // ncmds = 2
    std.mem.writeInt(u32, macho_buf[20..24], 40, .little); // sizeofcmds = 24 + 16
    // Cmd 0 @ 32: LC_BUILD_VERSION (size 24)
    std.mem.writeInt(u32, macho_buf[32..36], audit_mod.LC_BUILD_VERSION, .little);
    std.mem.writeInt(u32, macho_buf[36..40], 24, .little);
    std.mem.writeInt(u32, macho_buf[40..44], audit_mod.PLATFORM_MACOS, .little);
    std.mem.writeInt(u32, macho_buf[44..48], (13 << 16), .little);
    std.mem.writeInt(u32, macho_buf[48..52], (14 << 16), .little);
    // Cmd 1 @ 56: LC_CODE_SIGNATURE (size 16) pointing to offset 96, size 64
    std.mem.writeInt(u32, macho_buf[56..60], audit_mod.LC_CODE_SIGNATURE, .little);
    std.mem.writeInt(u32, macho_buf[60..64], 16, .little);
    std.mem.writeInt(u32, macho_buf[64..68], 96, .little);
    std.mem.writeInt(u32, macho_buf[68..72], 64, .little);
    // CS_SuperBlob @ 96: magic=0xfade0cc0, length=64, count=1
    std.mem.writeInt(u32, macho_buf[96..100], audit_mod.CSMAGIC_EMBEDDED_SIGNATURE, .big);
    std.mem.writeInt(u32, macho_buf[100..104], 64, .big);
    std.mem.writeInt(u32, macho_buf[104..108], 1, .big);
    // CS_BlobIndex[0] @ 108: type=0 (CSSLOT_CODEDIRECTORY), offset=20
    std.mem.writeInt(u32, macho_buf[108..112], 0, .big);
    std.mem.writeInt(u32, macho_buf[112..116], 20, .big);
    // CS_CodeDirectory @ 116: magic=0xfade0c02, length=44
    std.mem.writeInt(u32, macho_buf[116..120], audit_mod.CSMAGIC_CODEDIRECTORY, .big);
    std.mem.writeInt(u32, macho_buf[120..124], 44, .big);

    var m_info = try audit_mod.inspectMachO64BytesAlloc(alloc, &macho_buf);
    defer m_info.deinit();
    try std.testing.expect(m_info.is_macho64);
    try std.testing.expect(m_info.is_arm64);
    try std.testing.expect(!m_info.load_commands_truncated);
    try std.testing.expect(m_info.has_build_version);
    try std.testing.expectEqual(audit_mod.PLATFORM_MACOS, m_info.platform);
    try std.testing.expectEqual(@as(u16, 13), m_info.minos_major);
    try std.testing.expect(m_info.has_code_signature);
    try std.testing.expectEqual(@as(u32, 1), m_info.code_signature_count);
    try std.testing.expect(m_info.code_signature_valid_superblob);
    try std.testing.expect(m_info.isOk());

    // Fake 4-byte 0xfade0cc0 LC_CODE_SIGNATURE (missing CS_SuperBlob length/count & CS_CodeDirectory) MUST fail closed!
    var macho_fake_sig = macho_buf;
    std.mem.writeInt(u32, macho_fake_sig[68..72], 4, .little);
    var m_fake = try audit_mod.inspectMachO64BytesAlloc(alloc, &macho_fake_sig);
    defer m_fake.deinit();
    try std.testing.expect(!m_fake.code_signature_valid_superblob);
    try std.testing.expect(!m_fake.isOk());

    // LC_LOAD_UPWARD_DYLIB loading forbidden libnode.dylib MUST fail closed!
    var macho_upward = macho_buf;
    std.mem.writeInt(u32, macho_upward[16..20], 3, .little);
    std.mem.writeInt(u32, macho_upward[20..24], 40 + 40, .little);
    // Move SuperBlob to offset 160
    std.mem.writeInt(u32, macho_upward[64..68], 160, .little);
    @memcpy(macho_upward[160..224], macho_buf[96..160]);
    // Cmd 2 @ 72: LC_LOAD_UPWARD_DYLIB (size 40, name_off=24, "libnode.dylib\0")
    std.mem.writeInt(u32, macho_upward[72..76], audit_mod.LC_LOAD_UPWARD_DYLIB, .little);
    std.mem.writeInt(u32, macho_upward[76..80], 40, .little);
    std.mem.writeInt(u32, macho_upward[80..84], 24, .little);
    @memcpy(macho_upward[96 .. 96 + 14], "libnode.dylib\x00");
    var m_upw = try audit_mod.inspectMachO64BytesAlloc(alloc, &macho_upward);
    defer m_upw.deinit();
    try std.testing.expectEqual(@as(usize, 1), m_upw.forbidden.len);
    try std.testing.expect(!m_upw.isOk());

    // name_off < 24 in dylib command MUST fail closed as truncated/malformed!
    var macho_bad_nameoff = macho_upward;
    std.mem.writeInt(u32, macho_bad_nameoff[80..84], 8, .little);
    var m_bno = try audit_mod.inspectMachO64BytesAlloc(alloc, &macho_bad_nameoff);
    defer m_bno.deinit();
    try std.testing.expect(m_bno.load_commands_truncated);
    try std.testing.expect(!m_bno.isOk());

    // Truncated Mach-O load commands (cmdsize=0 or sizeofcmds > buf.len) must fail closed
    var macho_trunc = macho_buf;
    std.mem.writeInt(u32, macho_trunc[20..24], 4096, .little);
    var m_trunc = try audit_mod.inspectMachO64BytesAlloc(alloc, &macho_trunc);
    defer m_trunc.deinit();
    try std.testing.expect(m_trunc.load_commands_truncated);
    try std.testing.expect(!m_trunc.isOk());

    // Duplicate LC_CODE_SIGNATURE (second invalid) resets superblob validity and fails closed
    var macho_dup = macho_buf;
    std.mem.writeInt(u32, macho_dup[16..20], 3, .little);
    std.mem.writeInt(u32, macho_dup[20..24], 56, .little);
    std.mem.writeInt(u32, macho_dup[72..76], audit_mod.LC_CODE_SIGNATURE, .little);
    std.mem.writeInt(u32, macho_dup[76..80], 16, .little);
    std.mem.writeInt(u32, macho_dup[80..84], 176, .little); // points to zeros (invalid magic)
    std.mem.writeInt(u32, macho_dup[84..88], 16, .little);
    var m_dup = try audit_mod.inspectMachO64BytesAlloc(alloc, &macho_dup);
    defer m_dup.deinit();
    try std.testing.expectEqual(@as(u32, 2), m_dup.code_signature_count);
    try std.testing.expect(!m_dup.code_signature_valid_superblob);
    try std.testing.expect(!m_dup.isOk());

    // Build synthetic ELF64 EM_AARCH64 with 2 PT_LOAD segments aligned to 0x4000 (16 KB)
    var elf_buf: [256]u8 = @splat(0);
    elf_buf[0] = 0x7f;
    elf_buf[1] = 'E';
    elf_buf[2] = 'L';
    elf_buf[3] = 'F';
    elf_buf[4] = 2; // ELFCLASS64
    elf_buf[5] = 1; // ELFDATA2LSB
    std.mem.writeInt(u16, elf_buf[18..20], 183, .little); // EM_AARCH64
    std.mem.writeInt(u64, elf_buf[32..40], 64, .little); // e_phoff = 64
    std.mem.writeInt(u16, elf_buf[54..56], 56, .little); // e_phentsize = 56
    std.mem.writeInt(u16, elf_buf[56..58], 2, .little); // e_phnum = 2
    // Phdr 0 @ 64: PT_LOAD, p_offset=0, p_vaddr=0, p_filesz=128, p_align=0x4000
    std.mem.writeInt(u32, elf_buf[64..68], 1, .little);
    std.mem.writeInt(u64, elf_buf[64 + 32 ..][0..8], 128, .little);
    std.mem.writeInt(u64, elf_buf[64 + 48 ..][0..8], 0x4000, .little);
    // Phdr 1 @ 120: PT_LOAD, p_offset=128, p_vaddr=0x4080 (congruent mod 0x4000!), p_filesz=64, p_align=0x4000
    std.mem.writeInt(u32, elf_buf[120..124], 1, .little);
    std.mem.writeInt(u64, elf_buf[120 + 8 ..][0..8], 128, .little);
    std.mem.writeInt(u64, elf_buf[120 + 16 ..][0..8], 0x4080, .little);
    std.mem.writeInt(u64, elf_buf[120 + 32 ..][0..8], 64, .little);
    std.mem.writeInt(u64, elf_buf[120 + 48 ..][0..8], 0x4000, .little);

    var e_ok = try audit_mod.inspectElf64BytesAlloc(alloc, &elf_buf, "2.36");
    defer e_ok.deinit();
    try std.testing.expect(e_ok.is_elf64);
    try std.testing.expect(e_ok.is_aarch64);
    try std.testing.expect(!e_ok.phdr_table_truncated);
    try std.testing.expectEqual(@as(usize, 2), e_ok.pt_load_count);
    try std.testing.expectEqual(@as(u64, 0x4000), e_ok.min_pt_load_align);
    try std.testing.expect(e_ok.all_pt_load_16kb_aligned);
    try std.testing.expect(e_ok.isOk());

    // Non-power-of-two 0xc000 (48 KB) must fail power-of-two check
    var elf_nonpow2 = elf_buf;
    std.mem.writeInt(u64, elf_nonpow2[120 + 48 ..][0..8], 0xc000, .little);
    var e_np2 = try audit_mod.inspectElf64BytesAlloc(alloc, &elf_nonpow2, "2.36");
    defer e_np2.deinit();
    try std.testing.expect(!e_np2.pt_load_power_of_two_ok);
    try std.testing.expect(!e_np2.all_pt_load_16kb_aligned);

    // 64 KB p_align (0x10000) must enforce (p_offset % p_align) == (p_vaddr % p_align), NOT only % 0x4000!
    var elf_64k_bad = elf_buf;
    std.mem.writeInt(u64, elf_64k_bad[120 + 48 ..][0..8], 0x10000, .little);
    // p_offset=128, p_vaddr=0x4080 -> congruent mod 0x4000, INCONGRUENT mod 0x10000!
    var e_64k = try audit_mod.inspectElf64BytesAlloc(alloc, &elf_64k_bad, "2.36");
    defer e_64k.deinit();
    try std.testing.expect(!e_64k.pt_load_congruence_ok);
    try std.testing.expect(!e_64k.all_pt_load_16kb_aligned);

    // Broken Android 15 congruence (p_offset % 0x4000 != p_vaddr % 0x4000) must fail
    var elf_incongruent = elf_buf;
    std.mem.writeInt(u64, elf_incongruent[120 + 16 ..][0..8], 0x4100, .little);
    var e_inc = try audit_mod.inspectElf64BytesAlloc(alloc, &elf_incongruent, "2.36");
    defer e_inc.deinit();
    try std.testing.expect(!e_inc.pt_load_congruence_ok);
    try std.testing.expect(!e_inc.all_pt_load_16kb_aligned);

    // Out-of-bounds segment (p_offset + p_filesz > buf.len) must fail UNCONDITIONALLY in isOk()!
    var elf_oob = elf_buf;
    std.mem.writeInt(u64, elf_oob[120 + 32 ..][0..8], 9999, .little);
    var e_oob = try audit_mod.inspectElf64BytesAlloc(alloc, &elf_oob, "2.36");
    defer e_oob.deinit();
    try std.testing.expect(!e_oob.pt_load_bounds_ok);
    try std.testing.expect(!e_oob.all_pt_load_16kb_aligned);
    try std.testing.expect(!e_oob.isOk());

    // Section-header-stripped ELF64 (e_shoff=0, e_shnum=0) MUST still inspect PT_DYNAMIC DT_NEEDED & DT_VERNEED!
    var elf_stripped: [512]u8 = @splat(0);
    elf_stripped[0] = 0x7f;
    elf_stripped[1] = 'E';
    elf_stripped[2] = 'L';
    elf_stripped[3] = 'F';
    elf_stripped[4] = 2;
    elf_stripped[5] = 1;
    std.mem.writeInt(u16, elf_stripped[18..20], 62, .little); // EM_X86_64
    std.mem.writeInt(u64, elf_stripped[32..40], 64, .little); // e_phoff = 64
    std.mem.writeInt(u16, elf_stripped[54..56], 56, .little); // e_phentsize = 56
    std.mem.writeInt(u16, elf_stripped[56..58], 2, .little); // e_phnum = 2 (PT_LOAD + PT_DYNAMIC)
    // Phdr 0 @ 64: PT_LOAD covering [0..512] at vaddr 0
    std.mem.writeInt(u32, elf_stripped[64..68], 1, .little);
    std.mem.writeInt(u64, elf_stripped[64 + 32 ..][0..8], 512, .little);
    std.mem.writeInt(u64, elf_stripped[64 + 48 ..][0..8], 0x1000, .little);
    // Phdr 1 @ 120: PT_DYNAMIC at offset 192, size 96
    std.mem.writeInt(u32, elf_stripped[120..124], 2, .little);
    std.mem.writeInt(u64, elf_stripped[120 + 8 ..][0..8], 192, .little);
    std.mem.writeInt(u64, elf_stripped[120 + 16 ..][0..8], 192, .little);
    std.mem.writeInt(u64, elf_stripped[120 + 32 ..][0..8], 96, .little);
    // Dynamic entries @ 192: DT_STRTAB=320, DT_STRSZ=64, DT_NEEDED=1("libnode.so"), DT_VERNEED=400, DT_VERNEEDNUM=1, DT_NULL
    std.mem.writeInt(i64, elf_stripped[192..200], 5, .little);
    std.mem.writeInt(u64, elf_stripped[200..208], 320, .little);
    std.mem.writeInt(i64, elf_stripped[208..216], 10, .little);
    std.mem.writeInt(u64, elf_stripped[216..224], 64, .little);
    std.mem.writeInt(i64, elf_stripped[224..232], 1, .little);
    std.mem.writeInt(u64, elf_stripped[232..240], 1, .little);
    std.mem.writeInt(i64, elf_stripped[240..248], 0x6ffffffe, .little);
    std.mem.writeInt(u64, elf_stripped[248..256], 400, .little);
    std.mem.writeInt(i64, elf_stripped[256..264], 0x6fffffff, .little);
    std.mem.writeInt(u64, elf_stripped[264..272], 1, .little);
    std.mem.writeInt(i64, elf_stripped[272..280], 0, .little);
    // .dynstr @ 320: "\0libnode.so\0libc.so.6\0GLIBC_2.38\0"
    @memcpy(elf_stripped[320 .. 320 + 33], "\x00libnode.so\x00libc.so.6\x00GLIBC_2.38\x00");
    // .gnu.version_r @ 400: Elf64_Verneed (16 bytes) + Elf64_Vernaux (16 bytes)
    std.mem.writeInt(u16, elf_stripped[400..402], 1, .little); // vn_version
    std.mem.writeInt(u16, elf_stripped[402..404], 1, .little); // vn_cnt
    std.mem.writeInt(u32, elf_stripped[404..408], 12, .little); // vn_file -> "libc.so.6"
    std.mem.writeInt(u32, elf_stripped[408..412], 16, .little); // vn_aux -> +16
    std.mem.writeInt(u32, elf_stripped[412..416], 0, .little); // vn_next
    std.mem.writeInt(u32, elf_stripped[416 + 8 ..][0..4], 22, .little); // vna_name -> "GLIBC_2.38"
    std.mem.writeInt(u32, elf_stripped[416 + 12 ..][0..4], 0, .little); // vna_next

    var e_strp = try audit_mod.inspectElf64BytesAlloc(alloc, &elf_stripped, "2.36");
    defer e_strp.deinit();
    try std.testing.expect(e_strp.has_pt_dynamic);
    try std.testing.expectEqual(@as(usize, 1), e_strp.forbidden.len);
    try std.testing.expectEqualStrings("libnode.so", e_strp.forbidden[0]);
    try std.testing.expectEqual(@as(usize, 1), e_strp.glibc_violations.len);
    try std.testing.expectEqualStrings("GLIBC_2.38", e_strp.glibc_violations[0]);
    try std.testing.expect(!e_strp.isOk());

    // Truncated program header table (e_phnum=10 > buffer) must fail closed
    var elf_phdr_trunc = elf_buf;
    std.mem.writeInt(u16, elf_phdr_trunc[56..58], 10, .little);
    var e_trunc = try audit_mod.inspectElf64BytesAlloc(alloc, &elf_phdr_trunc, "2.36");
    defer e_trunc.deinit();
    try std.testing.expect(e_trunc.phdr_table_truncated);
    try std.testing.expect(!e_trunc.all_pt_load_16kb_aligned);
    try std.testing.expect(!e_trunc.isOk());

    // Lowering second PT_LOAD to 4 KB (0x1000) fails 16 KB check
    std.mem.writeInt(u64, elf_buf[120 + 48 ..][0..8], 0x1000, .little);
    var e_bad = try audit_mod.inspectElf64BytesAlloc(alloc, &elf_buf, "2.36");
    defer e_bad.deinit();
    try std.testing.expect(!e_bad.all_pt_load_16kb_aligned);
    try std.testing.expectEqual(@as(u64, 0x1000), e_bad.min_pt_load_align);
}

test "tsfgc test CLI arg parsing covers --dual-tier, --seed, --runs/--fuzz-runs, --filter, --json, and --help" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const th = try args_mod.parseArgs(a, &.{ "test", "--help" });
    try std.testing.expect(th == .help and th.help.exit_code == 0);
    try std.testing.expect(std.mem.indexOf(u8, args_mod.HELP_TEXT, "tsfgc test") == null);
    try std.testing.expect(std.mem.indexOf(u8, args_mod.HELP_TEXT, "  test [path]") != null);

    const t1 = try args_mod.parseArgs(a, &.{ "test", "suite/math.test.ts", "--dual-tier", "--seed", "0xdeadbeef", "--runs", "300", "--filter", "commut", "--json" });
    try std.testing.expect(t1 == .@"test");
    try std.testing.expectEqualStrings("suite/math.test.ts", t1.@"test".path);
    try std.testing.expect(t1.@"test".dual_tier);
    try std.testing.expectEqual(@as(u64, 0xdeadbeef), t1.@"test".seed.?);
    try std.testing.expectEqual(@as(u32, 300), t1.@"test".runs.?);
    try std.testing.expectEqualStrings("commut", t1.@"test".filter.?);
    try std.testing.expect(t1.@"test".json);

    const t2 = try args_mod.parseArgs(a, &.{ "test", "--fuzz-runs=50", "--seed=42" });
    try std.testing.expect(t2 == .@"test");
    try std.testing.expectEqualStrings(".", t2.@"test".path);
    try std.testing.expectEqual(@as(u32, 50), t2.@"test".runs.?);
    try std.testing.expectEqual(@as(u64, 42), t2.@"test".seed.?);

    const bad_runs = try args_mod.parseArgs(a, &.{ "test", "--runs", "0" });
    try std.testing.expect(bad_runs == .usage_error);
    const bad_seed = try args_mod.parseArgs(a, &.{ "test", "--seed", "nope" });
    try std.testing.expect(bad_seed == .usage_error);
}

test {
    _ = @import("tests-mixed-tier.zig");
    _ = @import("bindgen-parser.zig");
    _ = @import("bindgen-cpp.zig");
    _ = @import("bindgen-c.zig");
    _ = @import("bindgen-zig.zig");
    _ = @import("bindgen-rust.zig");
    _ = @import("cmd-test.zig");
    _ = @import("cmd-test-fuzz.zig");
    _ = @import("cmd-optimize-tbc.zig");
    _ = @import("aot-profile.zig");
    _ = @import("cmd-tpak.zig");
    _ = @import("pkg-tmeta-coroutines.zig");
    _ = @import("watch/hir-contract-diff.zig");
    _ = @import("watch/ecs-schema-diff.zig");
    _ = @import("watch/module-tx.zig");
    _ = @import("watch/workspace-watcher.zig");
}

test "Phase 2 DAP vm-inspector reads Vec3f/Quatf/Mat4f directly from vregs[] with zero vec_store allocs" {
    const alloc = std.testing.allocator;
    const vec_math = rt.core_rt.vec_math;
    const opV = struct {
        fn pack(kind: u8, base: u8) i32 {
            return @bitCast((@as(u32, kind) << 8) | base);
        }
    }.pack;
    const ops = [_]rt.bytecode.RawOpSpec{
        .{ .op = .fuel, .a = 1, .start = 0, .end = 4 },
        .{ .op = .const_f32, .dst = 0, .imm32 = @bitCast(@as(f32, 1.0)), .start = 4, .end = 8 },
        .{ .op = .const_f32, .dst = 1, .imm32 = @bitCast(@as(f32, 2.0)), .start = 8, .end = 12 },
        .{ .op = .const_f32, .dst = 2, .imm32 = @bitCast(@as(f32, 3.0)), .start = 12, .end = 16 },
        .{ .op = .vec_op, .dst = 3, .a = 0, .b = 3, .imm32 = opV(0, vec_math.VEC_OP_VEC3F), .start = 16, .end = 20 },
        .{ .op = .vec_op, .dst = 4, .a = 0, .b = 0, .imm32 = opV(0, vec_math.VEC_OP_QUATF_IDENTITY), .start = 20, .end = 24 },
        .{ .op = .vec_op, .dst = 5, .a = 0, .b = 0, .imm32 = opV(0, vec_math.VEC_OP_MAT4F_IDENTITY), .start = 24, .end = 28 },
        .{ .op = .const_i32, .dst = 6, .imm32 = 7, .start = 28, .end = 32 },
        .{ .op = .ret, .a = 6, .start = 32, .end = 36 },
    };
    var fid: [32]u8 = @splat(0);
    fid[0] = 0x77;
    const bytes = try rt.bytecode.encodeModule(alloc, .{
        .force_v3 = true,
        .module_id = @splat(0x71),
        .abi_hash = @splat(0x72),
        .static_schema_hash = @splat(0x73),
        .functions = &.{.{ .function_id = fid, .param_count = 0, .reg_count = 7, .ops = &ops }},
    });
    defer alloc.free(bytes);

    var sess = try inspector.VmDebugSession.initFromBytecode(alloc, "vec.ts", "vec", "main", bytes, &.{}, 0, &.{}, 1000);
    defer sess.deinit();
    try std.testing.expectEqual(@as(u64, 0), sess.runtime.vec_store.getAllocCount());
    // Step to last pause before ret where r3 (Vec3f), r4 (Quatf), r5 (Mat4f) are live
    try std.testing.expect(sess.start(true).stopped);
    while (sess.cursor + 1 < sess.events.items.len) {
        _ = sess.stepIn();
    }
    const vars = try sess.getVariablesAlloc(alloc, 11);
    defer {
        for (vars) |*v| v.deinit(alloc);
        alloc.free(vars);
    }
    var saw_v3 = false;
    var saw_q = false;
    var saw_m4 = false;
    for (vars) |v| {
        if (std.mem.eql(u8, v.name, "r3")) {
            try std.testing.expectEqualStrings("Vec3f(1, 2, 3)", v.value);
            saw_v3 = true;
        } else if (std.mem.eql(u8, v.name, "r4")) {
            try std.testing.expectEqualStrings("Quatf(0, 0, 0, 1)", v.value);
            saw_q = true;
        } else if (std.mem.eql(u8, v.name, "r5")) {
            try std.testing.expect(std.mem.startsWith(u8, v.value, "Mat4f([1, 0, 0, 0]"));
            saw_m4 = true;
        }
    }
    try std.testing.expect(saw_v3 and saw_q and saw_m4);

    // Also test direct live frame read via inspectLiveVregLocalAlloc
    const vm_inst = try rt.vm.VmInstance.create(sess.runtime, &sess.mod, &sess.runtime.capabilities, .{});
    defer vm_inst.destroy();
    try vm_inst.reg_file.ensureVregCapacity(alloc, 6);
    vm_inst.reg_file.vregs[0] = .{ 4.0, 5.0, 6.0, 0.0 };
    vm_inst.reg_file.scalars[3] = rt.vm.reg_file.packInlineVregRaw(0);
    vm_inst.reg_file.tags[3] = .vec3f;
    const af = rt.vm.ActiveRegFrame{
        .base = 0,
        .may_hold_ref = &sess.mod.functions[0].predecoded.may_hold_ref,
        .reg_count = 7,
        .is_pure_scalar_frame = true,
        .vreg_base = 0,
        .vreg_stride = sess.mod.functions[0].predecoded.vreg_stride,
    };
    const live_str = (try inspector.inspectLiveVregLocalAlloc(alloc, vm_inst, &sess.mod.functions[0], &af, 3)) orelse return error.TestUnexpectedResult;
    defer alloc.free(live_str);
    try std.testing.expectEqualStrings("Vec3f(4, 5, 6)", live_str);
}

test "TimeTravelRecorder evicted base rejects encodeTReplayAlloc instead of stamping current world" {
    const alloc = std.testing.allocator;
    const tt = @import("dap/time-travel.zig");
    var world = rt.ecs.DynamicEcsWorld.init(alloc);
    defer world.deinit();
    const pos_cid = try world.registerComponentSchema("Pos", &.{.{ .name = "x", .kind = .f32 }});
    const e0 = try world.spawn(rt.ecs.DynamicEcsWorld.maskFor(pos_cid));
    var rec = try tt.TimeTravelRecorder.init(alloc, 4, 99);
    defer rec.deinit();
    try rec.attachEcsWorld(&world);
    for (0..6) |fi| {
        const f: u32 = @intCast(fi);
        try world.setFieldF32(e0, pos_cid, 0, @floatFromInt(f + 1));
        _ = try rec.recordFrame(.{ .event_cursor = f, .fn_idx = 0, .pc = f, .source_start = 0, .source_end = 1, .line = 1, .col = 1, .call_depth = 1, .call_stack_len = 1, .call_stack = @splat(0), .local_count = 0, .locals = @splat(.{ .reg = 0, .tag = .@"undefined", .i32_val = 0, .payload = 0 }), .fuel_consumed = f, .world_seed = 99 });
    }
    try std.testing.expectEqual(@as(u32, 2), rec.startFrame());
    try std.testing.expectEqual(@as(u32, 5), rec.current_frame);
    try std.testing.expectError(error.BaseEcsSnapshotUnavailable, rec.encodeTReplayAlloc(alloc, .{
        .source_path = "/src/ev.ts", .source_text = "export function main(): i32 { return 0; }\n", .entry_name = "main", .tbc_bytes = "DUMMYTBC", .init_fn_indices = &.{}, .raw_args = &.{}, .fuel_limit = 1000,
    }));
    // Truncated replay header/section returns error.Truncated safely without integer overflow.
    var trunc_buf: [56]u8 = @splat(0);
    @memcpy(trunc_buf[0..8], tt.TREPLAY_MAGIC);
    std.mem.writeInt(u32, trunc_buf[8..12], tt.TREPLAY_VERSION, .little);
    std.mem.writeInt(u32, trunc_buf[32..36], 8, .little);
    @memcpy(trunc_buf[48..56], tt.DAP_SNAPSHOT_MAGIC);
    try std.testing.expectError(error.Truncated, tt.decodeTReplayAlloc(alloc, &trunc_buf));
}

test "TimeTravelRecorder 600-frame ring wrap, CoW ECS/globals reuse, stepBack, reverseContinue, and scrub" {
    const alloc = std.testing.allocator;
    const tt = @import("dap/time-travel.zig");
    const empty_loc = rt.vm.DebugLocalSnapshot{ .reg = 0, .tag = .@"undefined", .i32_val = 0, .payload = 0 };
    var rec = try tt.TimeTravelRecorder.init(alloc, 600, 0xCAFE_BABE_1234_5678);
    defer rec.deinit();
    const ecs_even = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    const ecs_odd = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    var globals = [_]tt.GlobalSnapshot{.{ .tag = .i32, .payload = 100 }};
    const t0 = std.Io.Timestamp.now(std.testing.io, .awake);
    var i: u32 = 0;
    while (i < 720) : (i += 1) {
        if (i == 500) globals[0].payload = 999;
        var locals: [tt.MAX_LOCALS]rt.vm.DebugLocalSnapshot = @splat(empty_loc);
        locals[0] = .{ .reg = 0, .tag = .i32, .i32_val = @intCast(i), .payload = i };
        locals[1] = .{ .reg = 1, .tag = .vec3f, .i32_val = 0, .payload = 0, .has_vec_data = true, .vec_data = .{ .{ @floatFromInt(i), 2.0, 3.0, 0.0 }, @splat(0.0), @splat(0.0), @splat(0.0) } };
        _ = try rec.recordFrame(.{ .event_cursor = i, .fn_idx = 0, .pc = i % 16, .source_start = i, .source_end = i + 1, .line = if (i == 610 or i == 680) 42 else 10 + (i % 5), .col = 3, .call_depth = 1, .call_stack_len = 1, .call_stack = @splat(0), .local_count = 2, .locals = locals, .fuel_consumed = i * 2, .world_seed = 0xCAFE_BABE_1234_5678, .globals = &globals, .ecs_bytes = if (i < 400) &ecs_even else &ecs_odd });
    }
    const elapsed_ns: u64 = @intCast(@max(@as(i96, 0), t0.untilNow(std.testing.io, .awake).toNanoseconds()));
    try std.testing.expect(elapsed_ns / 720 < 50_000);
    try std.testing.expectEqual(@as(usize, 600), rec.count);
    try std.testing.expectEqual(@as(u32, 120), rec.startFrame());
    try std.testing.expectEqual(@as(u32, 719), rec.endFrame());
    try std.testing.expectError(error.FrameNotInRing, rec.restoreFrame(119));
    const back1 = (try rec.stepBack()).?;
    try std.testing.expectEqual(@as(u32, 718), back1.frame);
    try std.testing.expectEqual(@as(i32, 718), back1.locals[0].i32_val);
    try std.testing.expectEqual(@as(f32, 718.0), back1.locals[1].vec_data[0][0]);
    try std.testing.expectEqual(@as(u64, 999), back1.globals[0].payload);
    try std.testing.expectEqualSlices(u8, &ecs_odd, back1.ecs_bytes.?);
    try std.testing.expectEqual(@as(u32, 680), (try rec.reverseContinue(&.{42})).?.frame);
    try std.testing.expectEqual(@as(u32, 610), (try rec.reverseContinue(&.{42})).?.frame);
    try std.testing.expectEqual(@as(u64, 100), (try rec.restoreFrame(499)).globals[0].payload);
    try std.testing.expectEqualSlices(u8, &ecs_even, (try rec.restoreFrame(399)).ecs_bytes.?);
}

test "TimeTravelRecorder TSFGREP1 round-trip, ECS hook, and SnapshotRing bidirectional scrub" {
    const alloc = std.testing.allocator;
    const tt = @import("dap/time-travel.zig");
    const empty_loc = rt.vm.DebugLocalSnapshot{ .reg = 0, .tag = .@"undefined", .i32_val = 0, .payload = 0 };
    var rec = try tt.TimeTravelRecorder.init(alloc, 600, 777);
    defer rec.deinit();
    var locals: [tt.MAX_LOCALS]rt.vm.DebugLocalSnapshot = @splat(empty_loc);
    locals[0] = .{ .reg = 0, .tag = .i32, .i32_val = 42, .payload = 42 };
    const globals = [_]tt.GlobalSnapshot{.{ .tag = .i32, .payload = 9 }};
    _ = try rec.recordFrame(.{ .event_cursor = 0, .fn_idx = 0, .pc = 0, .source_start = 0, .source_end = 5, .line = 1, .col = 1, .call_depth = 1, .call_stack_len = 1, .call_stack = @splat(0), .local_count = 1, .locals = locals, .fuel_consumed = 1, .world_seed = 777, .globals = &globals, .ecs_bytes = "ECS0" });
    try rec.recordInputEvent(0, .input, 99, "key:A");
    const encoded = try rec.encodeTReplayAlloc(alloc, .{ .source_path = "/src/game.ts", .source_text = "export function main(): i32 { return 42; }\n", .entry_name = "main", .tbc_bytes = "DUMMYTBC", .init_fn_indices = &.{}, .raw_args = &.{"42"}, .fuel_limit = 5000 });
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings(tt.TREPLAY_MAGIC, encoded[0..8]);
    var decoded = try tt.decodeTReplayAlloc(alloc, encoded);
    defer decoded.deinit();
    try std.testing.expectEqual(tt.TREPLAY_VERSION, decoded.header.version);
    try std.testing.expectEqual(@as(u64, 777), decoded.header.world_seed);
    try std.testing.expectEqual(@as(u32, 1), decoded.header.frame_count);
    try std.testing.expectEqualStrings("/src/game.ts", decoded.base.source_path);
    try std.testing.expectEqualStrings("DUMMYTBC", decoded.base.tbc_bytes);
    try std.testing.expectEqual(@as(usize, 1), decoded.events.len);
    try std.testing.expectEqual(tt.InputEventKind.input, decoded.events[0].kind);
    try std.testing.expectEqualStrings("key:A", decoded.events[0].data);
    try std.testing.expectEqual(@as(usize, 1), decoded.digests.len);
    try std.testing.expectEqual(rec.frameHash(0).?, decoded.digests[0].hash);
    var bad = try alloc.dupe(u8, encoded);
    defer alloc.free(bad);
    bad[0] = 'X';
    try std.testing.expectError(error.InvalidReplayMagic, tt.decodeTReplayAlloc(alloc, bad));

    const HookState = struct {
        value: u32 = 10,
        fn capture(ctx: ?*anyopaque, a: std.mem.Allocator) ![]u8 {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            const buf = try a.alloc(u8, 4);
            std.mem.writeInt(u32, buf[0..4], st.value, .little);
            return buf;
        }
        fn restore(ctx: ?*anyopaque, bytes: []const u8) !void {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            if (bytes.len != 4) return error.InvalidEcsBytes;
            st.value = std.mem.readInt(u32, bytes[0..4], .little);
        }
    };
    var state = HookState{};
    var hrec = try tt.TimeTravelRecorder.init(alloc, 600, 1);
    defer hrec.deinit();
    hrec.setEcsHook(.{ .ctx = &state, .capture_fn = HookState.capture, .restore_fn = HookState.restore });
    var f: u32 = 0;
    while (f < 5) : (f += 1) {
        state.value = 10 + f * 5;
        _ = try hrec.recordFrame(.{ .event_cursor = f, .fn_idx = 0, .pc = f, .source_start = 0, .source_end = 1, .line = 1 + f, .col = 1, .call_depth = 1, .call_stack_len = 1, .call_stack = @splat(0), .local_count = 0, .locals = @splat(empty_loc), .fuel_consumed = f, .world_seed = 1 });
    }
    try std.testing.expectEqual(@as(u32, 30), state.value);
    _ = try hrec.restoreFrame(1);
    try std.testing.expectEqual(@as(u32, 15), state.value);

    var world = rt.ecs.DynamicEcsWorld.init(alloc);
    defer world.deinit();
    const pos_cid = try world.registerComponentSchema("Pos", &.{.{ .name = "x", .kind = .f32 }});
    const e0 = try world.spawn(rt.ecs.DynamicEcsWorld.maskFor(pos_cid));
    var wrec = try tt.TimeTravelRecorder.init(alloc, 64, 42);
    defer wrec.deinit();
    try wrec.attachEcsWorld(&world);
    for (0..10) |fi| {
        const wf: u32 = @intCast(fi);
        try world.setFieldF32(e0, pos_cid, 0, @floatFromInt(wf + 1));
        _ = try wrec.recordFrame(.{ .event_cursor = wf, .fn_idx = 0, .pc = wf, .source_start = 0, .source_end = 1, .line = 1 + wf, .col = 1, .call_depth = 1, .call_stack_len = 1, .call_stack = @splat(0), .local_count = 0, .locals = @splat(empty_loc), .fuel_consumed = wf, .world_seed = 42 });
    }
    try std.testing.expectEqual(@as(u64, 1), wrec.ecs_serialize_count);
    try std.testing.expectEqual(@as(f32, 10.0), try world.getFieldF32(e0, pos_cid, 0));
    _ = try wrec.restoreFrame(4);
    try std.testing.expectEqual(@as(f32, 5.0), try world.getFieldF32(e0, pos_cid, 0));
    _ = try wrec.restoreFrame(7);
    try std.testing.expectEqual(@as(f32, 8.0), try world.getFieldF32(e0, pos_cid, 0));
    _ = try wrec.restoreFrame(0);
    try std.testing.expectEqual(@as(f32, 1.0), try world.getFieldF32(e0, pos_cid, 0));
    const wenc = try wrec.encodeTReplayAlloc(alloc, .{ .source_path = "/src/ecs.ts", .source_text = "export function main(): i32 { return 0; }\n", .entry_name = "main", .tbc_bytes = "DUMMYTBC", .init_fn_indices = &.{}, .raw_args = &.{}, .fuel_limit = 5000 });
    defer alloc.free(wenc);
    var wdec = try tt.decodeTReplayAlloc(alloc, wenc);
    defer wdec.deinit();
    var base_world = try rt.ecs.DynamicEcsWorld.deserialize(alloc, wdec.base.ecs_snapshot_bytes);
    defer base_world.deinit();
    try std.testing.expectEqual(@as(f32, 1.0), try base_world.getFieldF32(e0, pos_cid, 0));
}

test {
    _ = @import("cmd-replay-diff.zig");
    _ = @import("cmd-init-bench-trace.zig");
}
