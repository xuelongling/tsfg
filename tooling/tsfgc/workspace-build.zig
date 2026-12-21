// SPDX-License-Identifier: MIT
//! Workspace & Incremental Project Builder (`tsfgc build`), Single-Pass Dual-Artifact
//! Emission (`--emit tbc,hot-dll|tbc,hot-so`), Content-Addressed Caching (`.tsfg-cache/`),
//! and Structured NDJSON Watch Mode (`tsfgc build --watch --json-events`).
const std = @import("std");
const rt = @import("tsfg_runtime");
const args_mod = @import("args.zig");
const ju = @import("json-util.zig");
const paths = @import("paths.zig");
const fe_mod = @import("frontend-client.zig");
const core_mod = @import("core-ir-bridge.zig");
const aot_mod = @import("aot-linker.zig");
const pkg_mod = @import("pkg-manager.zig");
const pkg_deps = @import("pkg-deps.zig");
const pkg_tmeta = @import("pkg-tmeta-policy.zig");
const ws_manifest = @import("workspace-manifest.zig");
const ws_graph = @import("workspace-graph.zig");
const ws_cache = @import("workspace-cache.zig");
const ws_watcher = @import("watch/workspace-watcher.zig");
const aot_profile = @import("aot-profile.zig");

pub const TopoNodeInput = ws_graph.TopoNodeInput;
pub const TopoSortResult = ws_graph.TopoSortResult;
pub const topoSortWorkspaceNodesAlloc = ws_graph.topoSortWorkspaceNodesAlloc;
pub const WorkspaceTarget = ws_manifest.WorkspaceTarget;
pub const TargetBuildOutcome = ws_manifest.TargetBuildOutcome;

/// Build a single target using shared `FrontendClient` and `CoreIrBridge` instances.
/// When both `.tbc` and an AOT artifact are requested (`--emit tbc,hot-dll|tbc,hot-so` or `--aot`),
/// executes ONE frontend compile + ONE Core IR verification/codegen pass and caches both outputs.
pub fn buildSingleTargetWithClients(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    fe: *fe_mod.FrontendClient,
    bridge: *core_mod.CoreIrBridge,
    abs_proj: []const u8,
    manifest_path: []const u8,
    manifest_raw: []const u8,
    out_dir_override: ?[]const u8,
    cache_dir_override: ?[]const u8,
    opts: args_mod.BuildOpts,
    emit_tbc: bool,
    emit_aot: bool,
    aot_mode: []const u8,
    profile: []const u8,
    static_module_override: ?[]const u8,
    workspace_tpkg_overrides: ?*const std.StringHashMapUnmanaged([]const u8),
) !TargetBuildOutcome {
    const t_total = std.Io.Timestamp.now(io, .awake);

    const mf_parsed = std.json.parseFromSlice(std.json.Value, allocator, manifest_raw, .{}) catch {
        try ju.writeStderr(io, "r12-project-manifest: invalid JSON in tsfg.project.json\n");
        return error.InvalidManifest;
    };
    defer mf_parsed.deinit();
    if (mf_parsed.value != .object) {
        try ju.writeStderr(io, "r12-project-manifest: root must be a JSON object\n");
        return error.InvalidManifest;
    }
    const mf = mf_parsed.value.object;
    const proj_name = if (mf.get("name")) |v| (if (v == .string and v.string.len > 0) v.string else "tsfg_app") else "tsfg_app";
    const proj_ver = if (mf.get("version")) |v| (if (v == .string and v.string.len > 0) v.string else "0.1.0") else "0.1.0";
    const entry_fn = if (mf.get("entryFunction")) |v| (if (v == .string and v.string.len > 0) v.string else "main") else "main";
    const refl_mode: []const u8 = opts.reflection_mode orelse
        (if (mf.get("reflection")) |rv| (if (rv == .string) rv.string else "full") else "full");
    const execution_tier = pkg_mod.parseManifestExecutionTier(mf) catch {
        try ju.writeStderr(io, "r12-execution-tier-invalid: executionTier in tsfg.project.json must be \"aot\" or \"vm\"\n");
        return error.InvalidManifest;
    };
    const eff_aot_profile = aot_profile.resolveProfileFromManifest(mf, profile) catch {
        try ju.writeStderr(io, "r12-aot-profile-invalid: aotProfile in tsfg.project.json must be \"dev-hotreload\", \"release-patchable\", or \"release-lto\"\n");
        return error.InvalidManifest;
    };
    const manifest_static_mod = ws_manifest.parseManifestStaticModule(mf) catch {
        try ju.writeStderr(io, "r12-static-module-invalid: staticModule in tsfg.project.json must be a valid C identifier [A-Za-z_][A-Za-z0-9_]*\n");
        return error.InvalidManifest;
    };
    const eff_profile_str = eff_aot_profile.asStr();
    const eff_emit_tbc = if (execution_tier == .vm) true else emit_tbc;
    const eff_emit_aot = if (execution_tier == .vm) false else emit_aot;

    var effect_policies = try pkg_tmeta.parseEffectPoliciesAlloc(allocator, mf);
    defer effect_policies.deinit(allocator);
    switch (effect_policies) {
        .err_msg => |msg| {
            try ju.writeStderr(io, msg);
            try ju.writeStderr(io, "\n");
            return error.InvalidEffectPolicy;
        },
        .ok => {},
    }

    var src_rels: std.ArrayListUnmanaged([]const u8) = .empty;
    defer src_rels.deinit(allocator);
    if (mf.get("entries")) |ev| {
        if (ev == .array) {
            for (ev.array.items) |it| {
                if (it == .string and it.string.len > 0) try src_rels.append(allocator, it.string);
            }
        }
    }
    var primary_rel: []const u8 = if (mf.get("entryFile")) |ef|
        (if (ef == .string and ef.string.len > 0) ef.string else "")
    else
        "";
    if (primary_rel.len == 0 and src_rels.items.len > 0) primary_rel = src_rels.items[src_rels.items.len - 1];
    if (primary_rel.len == 0) primary_rel = "src/main.ts";

    var deps_ctx = pkg_mod.loadProjectDepsFromManifestWithOverrides(
        allocator,
        io,
        abs_proj,
        mf,
        workspace_tpkg_overrides,
    ) catch return error.ProjectDepFailed;
    defer deps_ctx.deinit();

    const pkg_source_modules = try pkg_deps.collectPackageSourceModulesAlloc(allocator, io, abs_proj, primary_rel, src_rels.items);
    defer {
        for (pkg_source_modules) |*m| m.deinit(allocator);
        allocator.free(pkg_source_modules);
    }
    const primary_norm_opt = try pkg_deps.normalizeRelPosixPathAlloc(allocator, primary_rel);
    defer if (primary_norm_opt) |pn| allocator.free(pn);
    const primary_norm: []const u8 = primary_norm_opt orelse primary_rel;

    // Collect absolute watched files (manifest + all resolved source modules + dep .tpkg files)
    var watched_list: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (watched_list.items) |w| allocator.free(w);
        watched_list.deinit(allocator);
    }
    var watched_seen = std.StringHashMapUnmanaged(void).empty;
    defer watched_seen.deinit(allocator);
    if (ju.fileExists(io, manifest_path)) {
        try ws_manifest.appendUniquePath(allocator, &watched_list, &watched_seen, manifest_path);
    }
    for (pkg_source_modules) |m| {
        const full_src = try std.fs.path.join(allocator, &.{ abs_proj, m.path });
        defer allocator.free(full_src);
        try ws_manifest.appendUniquePath(allocator, &watched_list, &watched_seen, full_src);
    }
    for (deps_ctx.dep_paths) |dp| {
        try ws_manifest.appendUniquePath(allocator, &watched_list, &watched_seen, dp);
    }

    const norm_target = args_mod.normalizeTargetName(opts.target) orelse {
        const msg = try std.fmt.allocPrint(allocator, "tsfgc build: unsupported target '{s}'\n", .{opts.target});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return error.UnsupportedTarget;
    };
    const eff_aot_mode = aot_mod.effectiveAotMode(norm_target, aot_mode);
    if (eff_emit_aot and args_mod.isIosTarget(norm_target) and !args_mod.isModeAllowedForTarget(norm_target, eff_aot_mode)) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "tsfgc build: App Store compliance violation: --target '{s}' forbids --mode '{s}' (only --mode static-obj or obj is permitted on iOS; use static AOT + .tbc/.tpak)\n",
            .{ norm_target, eff_aot_mode },
        );
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return error.IosDynamicCodeForbidden;
    }
    const is_wasm_target = std.mem.eql(u8, norm_target, aot_mod.WASM32_WEB_TARGET);
    const is_wasm_auto = eff_emit_aot and is_wasm_target and std.mem.eql(u8, opts.web_threading, "auto");
    const primary_web_threading: []const u8 = if (is_wasm_auto) "single" else opts.web_threading;
    const is_static_obj = eff_emit_aot and std.mem.eql(u8, eff_aot_mode, "static-obj");
    const resolved_static_slug: ?[]u8 = if (is_static_obj) blk: {
        if (static_module_override) |sm| break :blk try allocator.dupe(u8, sm);
        if (manifest_static_mod) |sm| break :blk try allocator.dupe(u8, sm);
        break :blk try aot_mod.sanitizeStaticSlugAlloc(allocator, proj_name);
    } else null;
    defer if (resolved_static_slug) |s| allocator.free(s);

    const watch_epoch: u64 = if (opts.watch) opts.watch_epoch else 0;
    const is_macos_dylib = eff_emit_aot and aot_mod.isMacosArm64Target(norm_target) and
        (std.mem.eql(u8, eff_aot_mode, "dylib") or std.mem.eql(u8, eff_aot_mode, "hot-dylib"));
    const macho_aot_probe_path: ?[]u8 = if (is_macos_dylib)
        try ws_manifest.buildAotOutputPathWithEpochAlloc(allocator, ".", proj_name, norm_target, eff_aot_mode, watch_epoch)
    else
        null;
    defer if (macho_aot_probe_path) |p| allocator.free(p);
    const macho_aot_basename: ?[]const u8 = if (macho_aot_probe_path) |p| std.fs.path.basename(p) else null;

    const key = try ws_cache.computeBuildKeyFullAlloc(
        allocator,
        manifest_raw,
        refl_mode,
        execution_tier.asStr(),
        deps_ctx.vm_tier_directives,
        eff_emit_tbc,
        eff_emit_aot,
        norm_target,
        eff_aot_mode,
        eff_profile_str,
        opts.web_threading,
        resolved_static_slug,
        macho_aot_basename,
        deps_ctx.dep_digests,
        pkg_source_modules,
    );
    const build_key = key.prefixed;
    errdefer allocator.free(build_key);

    const manifest_out_rel: ?[]const u8 = if (mf.get("outDir")) |ov|
        (if (ov == .string and ov.string.len > 0) ov.string else null)
    else
        null;
    const out_dir = if (out_dir_override) |od|
        try ju.resolvePathAlloc(allocator, io, od)
    else if (manifest_out_rel) |mor|
        if (std.fs.path.isAbsolute(mor)) try allocator.dupe(u8, mor) else try std.fs.path.join(allocator, &.{ abs_proj, mor })
    else
        try std.fs.path.join(allocator, &.{ abs_proj, "dist" });
    defer allocator.free(out_dir);

    const cache_dir = if (cache_dir_override) |cd|
        try ju.resolvePathAlloc(allocator, io, cd)
    else
        try std.fs.path.join(allocator, &.{ abs_proj, ".tsfg-cache" });
    defer allocator.free(cache_dir);

    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    try std.Io.Dir.cwd().createDirPath(io, cache_dir);

    const cache_file = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ cache_dir, key.hex[0..16] });
    defer allocator.free(cache_file);
    const cache_aot_file = try std.fmt.allocPrint(allocator, "{s}/{s}.{s}", .{ cache_dir, key.hex[0..16], ws_manifest.cacheArtifactExt(norm_target, eff_aot_mode) });
    defer allocator.free(cache_aot_file);
    const cache_pdb_file = try std.fmt.allocPrint(allocator, "{s}/{s}.pdb", .{ cache_dir, key.hex[0..16] });
    defer allocator.free(cache_pdb_file);
    const has_detached_debug = is_wasm_target or
        ((aot_mod.isLinuxArm64Target(norm_target) or aot_mod.isAndroidArm64Target(norm_target)) and std.mem.eql(u8, eff_aot_mode, "hot-so"));
    const cache_debug_file: ?[]u8 = if (has_detached_debug)
        try std.fmt.allocPrint(allocator, "{s}/{s}.{s}.debug", .{ cache_dir, key.hex[0..16], ws_manifest.cacheArtifactExt(norm_target, eff_aot_mode) })
    else
        null;
    defer if (cache_debug_file) |p| allocator.free(p);
    const cache_shared_aot_file: ?[]u8 = if (is_wasm_auto)
        try std.fmt.allocPrint(allocator, "{s}/{s}.shared.{s}", .{ cache_dir, key.hex[0..16], ws_manifest.cacheArtifactExt(norm_target, eff_aot_mode) })
    else
        null;
    defer if (cache_shared_aot_file) |p| allocator.free(p);
    const cache_shared_debug_file: ?[]u8 = if (is_wasm_auto)
        try std.fmt.allocPrint(allocator, "{s}/{s}.shared.wasm.debug", .{ cache_dir, key.hex[0..16] })
    else
        null;
    defer if (cache_shared_debug_file) |p| allocator.free(p);

    var artifacts = ws_cache.CachedBuildArtifacts{};
    defer artifacts.deinit(allocator);

    var cache_hit = false;
    var single_pass_dual = false;
    var timings = ju.StageTimingsNs{};

    if (!opts.clean) {
        cache_hit = ws_cache.tryLoadCachedArtifacts(
            allocator,
            io,
            cache_file,
            cache_aot_file,
            cache_pdb_file,
            cache_debug_file,
            cache_shared_aot_file,
            cache_shared_debug_file,
            build_key,
            eff_emit_tbc,
            eff_emit_aot,
            &artifacts,
        );
        if (cache_hit) {
            single_pass_dual = eff_emit_tbc and eff_emit_aot;
        }
    }

    const primary_abs = try std.fs.path.join(allocator, &.{ abs_proj, primary_rel });
    defer allocator.free(primary_abs);

    var aot_path: ?[]u8 = null;
    errdefer if (aot_path) |p| allocator.free(p);
    var pdb_path: ?[]u8 = null;
    errdefer if (pdb_path) |p| allocator.free(p);
    var debug_symbols_path: ?[]u8 = null;
    errdefer if (debug_symbols_path) |p| allocator.free(p);
    var shared_aot_path: ?[]u8 = null;
    errdefer if (shared_aot_path) |p| allocator.free(p);
    var shared_debug_symbols_path: ?[]u8 = null;
    errdefer if (shared_debug_symbols_path) |p| allocator.free(p);

    if (!cache_hit) {
        if (!ju.fileExists(io, primary_abs)) {
            const em = try std.fmt.allocPrint(allocator, "r12-project-entry: entry file '{s}' not found\n", .{primary_rel});
            defer allocator.free(em);
            try ju.writeStderr(io, em);
            return error.MissingEntryFile;
        }

        // 1. SINGLE Frontend pass (pipelining Core IR library preload behind frontend startup)
        var pending = try fe.beginCompile(.{
            .project_root = abs_proj,
            .root_file = primary_abs,
            .package_dts = deps_ctx.virtual_files,
            .target = norm_target,
            .prefer_binary_hir = true,
            .emit_timings = opts.timings,
        });
        errdefer pending.deinit(allocator);
        if (pending.in_flight and bridge.ctx == null) {
            bridge.preload();
        }
        var fe_res = try fe.finishCompile(&pending);
        defer fe_res.deinit();
        if (!fe_res.ok) {
            try ju.writeStderr(io, fe_res.error_message);
            try ju.writeStderr(io, "\n");
            return error.FrontendCompileFailed;
        }
        timings.frontend_snapshot_ns = fe_res.frontend_snapshot_ns;
        timings.hir_core_ir_ns = fe_res.hir_compile_ns;

        // 2. SINGLE Core IR pass: emit BOTH bytecode+tmeta AND AOT obj+entry in one call!
        const need_tmeta = eff_emit_tbc or effect_policies.ok.len > 0;
        var emit_flags: u32 = 0;
        if (eff_emit_tbc) emit_flags |= core_mod.EmitFlags.BYTECODE;
        if (need_tmeta) emit_flags |= core_mod.EmitFlags.TMETA;
        if (eff_emit_aot) {
            emit_flags |= aot_mod.buildCoreIrEmitFlagsWithThreading(
                norm_target,
                eff_aot_mode,
                eff_profile_str,
                false,
                null,
                false,
                primary_web_threading,
            );
        }
        single_pass_dual = eff_emit_tbc and eff_emit_aot;

        const core_entry_or_slug: []const u8 = resolved_static_slug orelse entry_fn;

        const triple = try aot_mod.targetToTriple(norm_target);
        const t_core = std.Io.Timestamp.now(io, .awake);
        var core_out = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
            .emit_flags = emit_flags,
            .bytecode_version = 3,
            .target_triple = triple,
            .entry_export_name = core_entry_or_slug,
            .emit_only_fn_ids = if (eff_emit_aot and deps_ctx.vm_tier_directives.len > 0) deps_ctx.vm_tier_directives else null,
        });
        defer core_out.deinit();
        const core_ns = ju.elapsedNs(t_core, io);
        if (eff_emit_aot) {
            timings.mlir_llvm_codegen_ns = core_ns;
        } else {
            timings.bytecode_emit_ns = core_ns;
        }

        if (core_out.status != 0 or (eff_emit_tbc and core_out.bytecode.len == 0) or (eff_emit_aot and core_out.aot_obj.len == 0)) {
            try ju.writeStderr(io, if (core_out.error_utf8.len > 0) core_out.error_utf8 else "tsfgc build: core-ir emit failed");
            try ju.writeStderr(io, "\n");
            return error.CoreIrEmitFailed;
        }

        if (effect_policies.ok.len > 0) {
            if (try pkg_tmeta.checkEffectPoliciesAlloc(allocator, effect_policies.ok, core_out.tmeta)) |policy_err| {
                defer allocator.free(policy_err);
                try ju.writeStderr(io, policy_err);
                try ju.writeStderr(io, "\n");
                return error.EffectPolicyViolation;
            }
        }

        if (eff_emit_tbc) {
            const abi_env = try pkg_mod.buildCanonicalAbiEnvelopeForTargetAlloc(allocator, proj_name, norm_target);
            artifacts.abi_bytes = abi_env.bytes;
            defer allocator.free(abi_env.abi_hash);
            artifacts.tmeta_bytes = try pkg_tmeta.buildCanonicalTmetaEnvelopeFromCoreWithReflectionAlloc(allocator, proj_name, abi_env.abi_hash, core_out.tmeta, norm_target, refl_mode);
            artifacts.bc_bytes = try allocator.dupe(u8, core_out.bytecode);
            artifacts.zig_bindings = try std.fmt.allocPrint(
                allocator,
                "// SPDX-License-Identifier: MIT\n// Auto-generated tsfg ABI bindings for {s}\npub const ABI_HASH = \"{s}\";\n",
                .{ proj_name, abi_env.abi_hash },
            );

            var mod = try rt.bytecode.verifyAndPredecode(allocator, artifacts.bc_bytes, null);
            defer mod.deinit();
            const primary_src_opt: ?[]u8 = ju.readFileAlloc(allocator, io, primary_abs, 4 * 1024 * 1024) catch null;
            defer if (primary_src_opt) |s| allocator.free(s);
            const root_tmeta_exports = try pkg_mod.extractTmetaRootExportNamesAlloc(allocator, core_out.tmeta);
            defer {
                for (root_tmeta_exports) |en| allocator.free(en);
                allocator.free(root_tmeta_exports);
            }
            var exp_names: std.ArrayListUnmanaged([]const u8) = .empty;
            defer exp_names.deinit(allocator);
            var dts_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer dts_buf.deinit(allocator);
            try dts_buf.print(allocator, "// SPDX-License-Identifier: MIT\n// Declarations for {s}\n", .{proj_name});
            if (root_tmeta_exports.len > 0) {
                for (root_tmeta_exports) |exp_n| {
                    try exp_names.append(allocator, exp_n);
                    if (primary_src_opt) |src_text| {
                        if (pkg_mod.findExportedFnHeaderInSource(src_text, exp_n)) |sig| {
                            try dts_buf.print(allocator, "export declare function {s};\n", .{sig});
                            continue;
                        }
                    }
                    var param_cnt: usize = 0;
                    for (mod.functions) |f| {
                        if (f.is_exported and std.mem.eql(u8, f.name, exp_n)) {
                            param_cnt = f.param_count;
                            break;
                        }
                    }
                    try dts_buf.print(allocator, "export declare function {s}(", .{exp_n});
                    for (0..param_cnt) |pi| {
                        if (pi > 0) try dts_buf.appendSlice(allocator, ", ");
                        try dts_buf.print(allocator, "p{d}: i32", .{pi});
                    }
                    try dts_buf.appendSlice(allocator, "): i32;\n");
                }
            } else {
                for (mod.functions) |f| {
                    if (f.is_exported and f.name.len > 0) {
                        try exp_names.append(allocator, f.name);
                        if (primary_src_opt) |src_text| {
                            if (pkg_mod.findExportedFnHeaderInSource(src_text, f.name)) |sig| {
                                try dts_buf.print(allocator, "export declare function {s};\n", .{sig});
                                continue;
                            }
                        }
                        try dts_buf.print(allocator, "export declare function {s}(", .{f.name});
                        for (0..f.param_count) |pi| {
                            if (pi > 0) try dts_buf.appendSlice(allocator, ", ");
                            try dts_buf.print(allocator, "p{d}: i32", .{pi});
                        }
                        try dts_buf.appendSlice(allocator, "): i32;\n");
                    }
                }
            }
            artifacts.dts_text = try dts_buf.toOwnedSlice(allocator);

            const source_refs = try allocator.alloc(pkg_deps.SourceModuleRef, pkg_source_modules.len);
            defer allocator.free(source_refs);
            for (pkg_source_modules, 0..) |m, si| {
                source_refs[si] = .{ .path = m.path, .content = m.content };
            }

            const sealed = try pkg_mod.sealTpkgForTargetAlloc(
                allocator,
                proj_name,
                proj_ver,
                abi_env.abi_hash,
                artifacts.abi_bytes,
                artifacts.tmeta_bytes,
                artifacts.bc_bytes,
                exp_names.items,
                artifacts.dts_text,
                artifacts.zig_bindings,
                primary_norm,
                source_refs,
                execution_tier,
                norm_target,
            );
            defer allocator.free(sealed.digest);
            artifacts.tpkg_bytes = sealed.bytes;
        }

        var aot_sha: ?[]u8 = null;
        defer if (aot_sha) |s| allocator.free(s);
        var shared_aot_sha: ?[]u8 = null;
        defer if (shared_aot_sha) |s| allocator.free(s);
        if (eff_emit_aot) {
            const base_aot_out = try ws_manifest.buildAotOutputPathWithEpochAlloc(allocator, out_dir, proj_name, norm_target, eff_aot_mode, watch_epoch);
            defer allocator.free(base_aot_out);
            const aot_out = if (is_wasm_auto)
                try aot_mod.deriveWebVariantPathAlloc(allocator, base_aot_out, "single")
            else
                try allocator.dupe(u8, base_aot_out);
            defer allocator.free(aot_out);
            var art = try aot_mod.linkAotFromCoreOutput(allocator, io, sdk, &core_out, .{
                .target = norm_target,
                .web_threading = primary_web_threading,
                .mode = eff_aot_mode,
                .profile = eff_profile_str,
                .fast_dev = false,
                .emit_pdb = true,
                .out_dir = out_dir,
                .out_path = aot_out,
                .tag = proj_name,
                .source_hint = primary_abs,
                .frontend_snapshot_ns = fe_res.frontend_snapshot_ns,
                .hir_core_ir_ns = fe_res.hir_compile_ns,
                .mlir_llvm_codegen_ns = core_ns,
            });
            defer art.deinit();
            aot_path = try allocator.dupe(u8, art.out_path);
            if (art.pdb_path) |pp| pdb_path = try allocator.dupe(u8, pp);
            if (art.debug_symbols_path) |dp| debug_symbols_path = try allocator.dupe(u8, dp);
            timings.lld_link_ns = art.timings.lld_link_ns;

            // Cache the linked AOT binary & optional PDB / detached debug symbols inside `.tsfg-cache/`
            if (ju.readFileAlloc(allocator, io, art.out_path, 128 * 1024 * 1024)) |ab| {
                defer allocator.free(ab);
                aot_sha = try ju.sha256PrefixedAlloc(allocator, ab);
                try ju.writeFileBytes(io, cache_aot_file, ab);
            } else |_| {}
            if (art.pdb_path) |pp| {
                if (ju.readFileAlloc(allocator, io, pp, 128 * 1024 * 1024)) |pb| {
                    defer allocator.free(pb);
                    try ju.writeFileBytes(io, cache_pdb_file, pb);
                } else |_| {}
            }
            if (art.debug_symbols_path) |dp| {
                if (cache_debug_file) |cdf| {
                    if (ju.readFileAlloc(allocator, io, dp, 128 * 1024 * 1024)) |db| {
                        defer allocator.free(db);
                        try ju.writeFileBytes(io, cdf, db);
                    } else |_| {}
                }
            }

            if (is_wasm_auto) {
                const shared_emit_flags = aot_mod.buildCoreIrEmitFlagsWithThreading(
                    norm_target,
                    eff_aot_mode,
                    eff_profile_str,
                    false,
                    null,
                    false,
                    "shared",
                );
                const t_shared_core = std.Io.Timestamp.now(io, .awake);
                var shared_core = try bridge.compileHir(fe_res.hir_payload, fe_res.is_binary_hir, .{
                    .emit_flags = shared_emit_flags,
                    .bytecode_version = 3,
                    .target_triple = triple,
                    .entry_export_name = core_entry_or_slug,
                    .emit_only_fn_ids = if (deps_ctx.vm_tier_directives.len > 0) deps_ctx.vm_tier_directives else null,
                });
                defer shared_core.deinit();
                const shared_core_ns = ju.elapsedNs(t_shared_core, io);
                timings.mlir_llvm_codegen_ns +|= shared_core_ns;
                if (shared_core.status != 0 or shared_core.aot_obj.len == 0) {
                    try ju.writeStderr(io, if (shared_core.error_utf8.len > 0) shared_core.error_utf8 else "tsfgc build: shared wasm core-ir emit failed");
                    try ju.writeStderr(io, "\n");
                    return error.CoreIrEmitFailed;
                }
                const shared_aot_out = try aot_mod.deriveWebVariantPathAlloc(allocator, base_aot_out, "shared");
                defer allocator.free(shared_aot_out);
                var shared_art = try aot_mod.linkAotFromCoreOutput(allocator, io, sdk, &shared_core, .{
                    .target = norm_target,
                    .web_threading = "shared",
                    .mode = eff_aot_mode,
                    .profile = eff_profile_str,
                    .fast_dev = false,
                    .emit_pdb = true,
                    .out_dir = out_dir,
                    .out_path = shared_aot_out,
                    .tag = proj_name,
                    .source_hint = primary_abs,
                    .mlir_llvm_codegen_ns = shared_core_ns,
                });
                defer shared_art.deinit();
                shared_aot_path = try allocator.dupe(u8, shared_art.out_path);
                if (shared_art.debug_symbols_path) |sdp| {
                    shared_debug_symbols_path = try allocator.dupe(u8, sdp);
                }
                timings.lld_link_ns +|= shared_art.timings.lld_link_ns;

                if (cache_shared_aot_file) |csaf| {
                    if (ju.readFileAlloc(allocator, io, shared_art.out_path, 128 * 1024 * 1024)) |sab| {
                        defer allocator.free(sab);
                        shared_aot_sha = try ju.sha256PrefixedAlloc(allocator, sab);
                        try ju.writeFileBytes(io, csaf, sab);
                    } else |_| {}
                }
                if (shared_art.debug_symbols_path) |sdp| {
                    if (cache_shared_debug_file) |csdf| {
                        if (ju.readFileAlloc(allocator, io, sdp, 128 * 1024 * 1024)) |sdb| {
                            defer allocator.free(sdb);
                            try ju.writeFileBytes(io, csdf, sdb);
                        } else |_| {}
                    }
                }
            }
        }

        try ws_cache.writeCacheManifest(allocator, io, cache_file, build_key, &artifacts, aot_sha, shared_aot_sha);
    }

    var abi_path: ?[]u8 = null;
    var tmeta_path: ?[]u8 = null;
    var bc_path: ?[]u8 = null;
    var tpkg_path: ?[]u8 = null;
    var zig_path: ?[]u8 = null;
    var dts_path: ?[]u8 = null;
    errdefer {
        if (abi_path) |p| allocator.free(p);
        if (tmeta_path) |p| allocator.free(p);
        if (bc_path) |p| allocator.free(p);
        if (tpkg_path) |p| allocator.free(p);
        if (zig_path) |p| allocator.free(p);
        if (dts_path) |p| allocator.free(p);
    }

    if (eff_emit_tbc) {
        const artifact_stem = try ws_manifest.sanitizeArtifactStemAlloc(allocator, proj_name);
        defer allocator.free(artifact_stem);
        abi_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tsfgabi", .{ out_dir, artifact_stem });
        tmeta_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tmeta", .{ out_dir, artifact_stem });
        bc_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tbc", .{ out_dir, artifact_stem });
        tpkg_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tpkg", .{ out_dir, artifact_stem });
        zig_path = try std.fmt.allocPrint(allocator, "{s}/{s}_abi.zig", .{ out_dir, artifact_stem });
        dts_path = try std.fmt.allocPrint(allocator, "{s}/{s}.d.ts", .{ out_dir, artifact_stem });

        try ju.writeFileBytes(io, abi_path.?, artifacts.abi_bytes);
        try ju.writeFileBytes(io, tmeta_path.?, artifacts.tmeta_bytes);
        try ju.writeFileBytes(io, bc_path.?, artifacts.bc_bytes);
        try ju.writeFileBytes(io, tpkg_path.?, artifacts.tpkg_bytes);
        try ju.writeFileBytes(io, zig_path.?, artifacts.zig_bindings);
        try ju.writeFileBytes(io, dts_path.?, artifacts.dts_text);
    }

    if (cache_hit and eff_emit_aot) {
        const base_aot_out = try ws_manifest.buildAotOutputPathWithEpochAlloc(allocator, out_dir, proj_name, norm_target, eff_aot_mode, watch_epoch);
        defer allocator.free(base_aot_out);
        aot_path = if (is_wasm_auto)
            try aot_mod.deriveWebVariantPathAlloc(allocator, base_aot_out, "single")
        else
            try allocator.dupe(u8, base_aot_out);
        var need_write_aot = true;
        if (ju.readFileAlloc(allocator, io, aot_path.?, 128 * 1024 * 1024)) |existing| {
            defer allocator.free(existing);
            if (std.mem.eql(u8, existing, artifacts.cached_aot_bytes)) need_write_aot = false;
        } else |_| {}
        if (need_write_aot) {
            const is_obj_artifact = std.mem.eql(u8, eff_aot_mode, "obj") or
                std.mem.eql(u8, eff_aot_mode, "static-obj") or
                std.mem.endsWith(u8, aot_path.?, ".o") or
                std.mem.endsWith(u8, aot_path.?, ".obj");
            if (is_obj_artifact) {
                try ju.writeFileBytes(io, aot_path.?, artifacts.cached_aot_bytes);
            } else if (aot_mod.isMacosArm64Target(norm_target)) {
                // Fresh-inode rename prevents corrupting live mmap'd Mach-O code signature pages on macOS.
                try aot_mod.writeFileBytesFreshInode(allocator, io, aot_path.?, artifacts.cached_aot_bytes, true);
            } else {
                try ju.writeFileBytesExecutable(io, aot_path.?, artifacts.cached_aot_bytes);
            }
        }
        if (artifacts.cached_pdb_bytes.len > 0) {
            const ext = std.fs.path.extension(aot_path.?);
            const stem = if (ext.len > 0) aot_path.?[0 .. aot_path.?.len - ext.len] else aot_path.?;
            pdb_path = try std.fmt.allocPrint(allocator, "{s}.pdb", .{stem});
            try ju.writeFileBytes(io, pdb_path.?, artifacts.cached_pdb_bytes);
        }
        if (artifacts.cached_debug_symbols_bytes.len > 0) {
            debug_symbols_path = try std.fmt.allocPrint(allocator, "{s}.debug", .{aot_path.?});
            try ju.writeFileBytes(io, debug_symbols_path.?, artifacts.cached_debug_symbols_bytes);
        }
        if (is_wasm_auto and artifacts.cached_shared_aot_bytes.len > 0) {
            shared_aot_path = try aot_mod.deriveWebVariantPathAlloc(allocator, base_aot_out, "shared");
            try ju.writeFileBytes(io, shared_aot_path.?, artifacts.cached_shared_aot_bytes);
            if (artifacts.cached_shared_debug_symbols_bytes.len > 0) {
                shared_debug_symbols_path = try std.fmt.allocPrint(allocator, "{s}.debug", .{shared_aot_path.?});
                try ju.writeFileBytes(io, shared_debug_symbols_path.?, artifacts.cached_shared_debug_symbols_bytes);
            }
        }
    }

    const output_digest = try ws_cache.computeOutputDigestAlloc(allocator, io, &artifacts, eff_emit_tbc, aot_path);
    errdefer allocator.free(output_digest);

    timings.total_ns = ju.elapsedNs(t_total, io);

    return TargetBuildOutcome{
        .allocator = allocator,
        .name = try allocator.dupe(u8, proj_name),
        .project_dir = try allocator.dupe(u8, abs_proj),
        .build_key = build_key,
        .output_digest = output_digest,
        .reflection_mode = try allocator.dupe(u8, refl_mode),
        .execution_tier = try allocator.dupe(u8, execution_tier.asStr()),
        .aot_profile = try allocator.dupe(u8, eff_profile_str),
        .static_module = if (resolved_static_slug) |s| try allocator.dupe(u8, s) else null,
        .cache_hit = cache_hit,
        .single_pass_dual_emit = single_pass_dual,
        .abi_path = abi_path,
        .tmeta_path = tmeta_path,
        .bc_path = bc_path,
        .tpkg_path = tpkg_path,
        .zig_path = zig_path,
        .dts_path = dts_path,
        .aot_path = aot_path,
        .pdb_path = pdb_path,
        .debug_symbols_path = debug_symbols_path,
        .shared_aot_path = shared_aot_path,
        .shared_debug_symbols_path = shared_debug_symbols_path,
        .watched_files = try watched_list.toOwnedSlice(allocator),
        .timings = timings,
    };
}

/// Unified entry point for `tsfgc build` (single project, multi-target workspace, dual emit, and `--watch --json-events`).
pub fn runBuildOrWorkspaceCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    sdk: *const paths.SdkPaths,
    opts: args_mod.BuildOpts,
) !u8 {
    const t_total = std.Io.Timestamp.now(io, .awake);
    const resolved = try ws_manifest.resolveManifestAndRootAlloc(allocator, io, opts);
    defer allocator.free(resolved.abs_proj);
    defer allocator.free(resolved.manifest_path);

    if (!ju.fileExists(io, resolved.manifest_path)) {
        const msg = try std.fmt.allocPrint(allocator, "r12-project-manifest: tsfg.project.json not found in '{s}'\n", .{resolved.abs_proj});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }

    const manifest_raw = try ju.readFileAlloc(allocator, io, resolved.manifest_path, 4 * 1024 * 1024);
    defer allocator.free(manifest_raw);
    const mf_parsed = std.json.parseFromSlice(std.json.Value, allocator, manifest_raw, .{}) catch {
        try ju.writeStderr(io, "r12-project-manifest: invalid JSON in tsfg.project.json\n");
        return 2;
    };
    defer mf_parsed.deinit();
    if (mf_parsed.value != .object) {
        try ju.writeStderr(io, "r12-project-manifest: root must be a JSON object\n");
        return 2;
    }
    const root_mf = mf_parsed.value.object;

    // Check if root manifest is a workspace / multi-target manifest
    const ws_targets_opt = ws_manifest.loadWorkspaceTargetsAlloc(allocator, io, resolved.abs_proj, resolved.manifest_path, root_mf, opts) catch return 2;
    if (ws_targets_opt) |ws_targets| {
        defer {
            for (ws_targets) |*t| t.deinit(allocator);
            allocator.free(ws_targets);
        }

        const topo_nodes = try allocator.alloc(TopoNodeInput, ws_targets.len);
        defer allocator.free(topo_nodes);
        for (ws_targets, 0..) |t, i| {
            topo_nodes[i] = .{
                .name = t.name,
                .rel_path = t.rel_path,
                .project_dir = t.project_dir,
                .out_tpkg_path = t.out_tpkg_path,
                .depends_on = t.explicit_depends_on,
                .dep_pkg_names = t.dep_pkg_names,
                .dep_pkg_paths = t.dep_pkg_paths,
            };
        }

        var topo_res = try topoSortWorkspaceNodesAlloc(allocator, topo_nodes);
        defer topo_res.deinit(allocator);
        const order = switch (topo_res) {
            .ok => |o| o,
            .cycle => |msg| {
                try ju.writeStderr(io, msg);
                try ju.writeStderr(io, "\n");
                return 2;
            },
        };

        if (opts.watch) {
            return ws_watcher.runBuildWatchLoop(allocator, io, sdk, resolved.abs_proj, true, ws_targets, order, opts);
        }

        const ws_adj = try ws_graph.buildDownstreamAdjacency(allocator, ws_targets);
        defer {
            for (ws_adj) |*l| l.deinit(allocator);
            allocator.free(ws_adj);
        }

        var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
        defer fe.deinit();
        var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
        defer bridge.deinit();

        var tpkg_map = std.StringHashMapUnmanaged([]const u8).empty;
        defer tpkg_map.deinit(allocator);
        var tpkg_owned: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (tpkg_owned.items) |s| allocator.free(s);
            tpkg_owned.deinit(allocator);
        }

        var outcomes: std.ArrayListUnmanaged(TargetBuildOutcome) = .empty;
        defer {
            for (outcomes.items) |*o| o.deinit();
            outcomes.deinit(allocator);
        }

        var rebuilt_count: usize = 0;
        var cache_hit_count: usize = 0;
        var agg_timings = ju.StageTimingsNs{};

        for (order) |idx| {
            const t = &ws_targets[idx];
            const t_mf_raw = if (t.inline_manifest_json) |ij|
                try allocator.dupe(u8, ij)
            else
                try ju.readFileAlloc(allocator, io, t.manifest_path, 4 * 1024 * 1024);
            defer allocator.free(t_mf_raw);

            var ancestor_tpkgs = try ws_graph.buildTargetAncestorTpkgMapAlloc(allocator, ws_targets, ws_adj, idx, &tpkg_map);
            defer ancestor_tpkgs.deinit(allocator);

            const res = buildSingleTargetWithClients(
                allocator,
                io,
                sdk,
                &fe,
                &bridge,
                t.project_dir,
                t.manifest_path,
                t_mf_raw,
                t.out_dir,
                t.cache_dir,
                opts,
                t.emit_tbc,
                t.emit_aot,
                t.aot_mode,
                t.profile,
                t.static_module,
                &ancestor_tpkgs,
            ) catch return 2;

            if (res.tpkg_path) |tp| {
                const tp_copy = try allocator.dupe(u8, tp);
                try tpkg_owned.append(allocator, tp_copy);
                try tpkg_map.put(allocator, t.name, tp_copy);
            }
            if (res.cache_hit) {
                cache_hit_count += 1;
            } else {
                rebuilt_count += 1;
            }
            agg_timings.frontend_snapshot_ns +|= res.timings.frontend_snapshot_ns;
            agg_timings.hir_core_ir_ns +|= res.timings.hir_core_ir_ns;
            agg_timings.bytecode_emit_ns +|= res.timings.bytecode_emit_ns;
            agg_timings.mlir_llvm_codegen_ns +|= res.timings.mlir_llvm_codegen_ns;
            agg_timings.lld_link_ns +|= res.timings.lld_link_ns;

            try outcomes.append(allocator, res);
            if (opts.json_events) {
                try ws_watcher.emitWatchRebuiltEvent(allocator, io, &outcomes.items[outcomes.items.len - 1], true, &.{});
            }
        }
        agg_timings.total_ns = ju.elapsedNs(t_total, io);

        var summary: std.ArrayListUnmanaged(u8) = .empty;
        defer summary.deinit(allocator);
        try summary.appendSlice(allocator, "{\"status\":\"ok\",\"workspace\":true,\"buildOrder\":[");
        for (order, 0..) |idx, i| {
            if (i > 0) try summary.append(allocator, ',');
            try ju.appendJsonString(&summary, allocator, ws_targets[idx].name);
        }
        try summary.print(allocator, "],\"targetCount\":{d},\"rebuiltCount\":{d},\"cacheHitCount\":{d},\"targets\":[", .{
            ws_targets.len,
            rebuilt_count,
            cache_hit_count,
        });
        for (outcomes.items, 0..) |*o, i| {
            if (i > 0) try summary.append(allocator, ',');
            try summary.appendSlice(allocator, "{\"name\":");
            try ju.appendJsonString(&summary, allocator, o.name);
            try summary.appendSlice(allocator, ",\"projectDir\":");
            try ju.appendJsonString(&summary, allocator, o.project_dir);
            try summary.appendSlice(allocator, ",\"buildKey\":");
            try ju.appendJsonString(&summary, allocator, o.build_key);
            try summary.appendSlice(allocator, ",\"executionTier\":");
            try ju.appendJsonString(&summary, allocator, o.execution_tier);
            try summary.appendSlice(allocator, ",\"aotProfile\":");
            try ju.appendJsonString(&summary, allocator, o.aot_profile);
            if (o.static_module) |sm| {
                try summary.appendSlice(allocator, ",\"staticModule\":");
                try ju.appendJsonString(&summary, allocator, sm);
            }
            try summary.print(allocator, ",\"cacheHit\":{s},\"skipped\":{s},\"singlePassDualEmit\":{s},\"outputDigest\":", .{
                if (o.cache_hit) "true" else "false",
                if (o.cache_hit) "true" else "false",
                if (o.single_pass_dual_emit) "true" else "false",
            });
            try ju.appendJsonString(&summary, allocator, o.output_digest);
            try summary.appendSlice(allocator, ",\"paths\":{\"abiPath\":");
            try ws_manifest.appendNullableJsonStr(&summary, allocator, o.abi_path);
            try summary.appendSlice(allocator, ",\"tmetaPath\":");
            try ws_manifest.appendNullableJsonStr(&summary, allocator, o.tmeta_path);
            try summary.appendSlice(allocator, ",\"bytecodePath\":");
            try ws_manifest.appendNullableJsonStr(&summary, allocator, o.bc_path);
            try summary.appendSlice(allocator, ",\"tpkgPath\":");
            try ws_manifest.appendNullableJsonStr(&summary, allocator, o.tpkg_path);
            try summary.appendSlice(allocator, ",\"zigBindingsPath\":");
            try ws_manifest.appendNullableJsonStr(&summary, allocator, o.zig_path);
            try summary.appendSlice(allocator, ",\"dtsPath\":");
            try ws_manifest.appendNullableJsonStr(&summary, allocator, o.dts_path);
            try summary.appendSlice(allocator, ",\"aotPath\":");
            try ws_manifest.appendNullableJsonStr(&summary, allocator, o.aot_path);
            try summary.appendSlice(allocator, ",\"pdbPath\":");
            try ws_manifest.appendNullableJsonStr(&summary, allocator, o.pdb_path);
            try summary.appendSlice(allocator, ",\"debugSymbolsPath\":");
            try ws_manifest.appendNullableJsonStr(&summary, allocator, o.debug_symbols_path);
            if (o.shared_aot_path) |sp| {
                try summary.appendSlice(allocator, ",\"sharedAotPath\":");
                try ju.appendJsonString(&summary, allocator, sp);
            }
            if (o.shared_debug_symbols_path) |sdp| {
                try summary.appendSlice(allocator, ",\"sharedDebugSymbolsPath\":");
                try ju.appendJsonString(&summary, allocator, sdp);
            }
            try summary.appendSlice(allocator, "}}");
        }
        try summary.append(allocator, ']');
        if (opts.timings) {
            try summary.appendSlice(allocator, ",\"timingsMs\":");
            try agg_timings.appendJson(&summary, allocator);
        }
        try summary.appendSlice(allocator, "}\n");

        if (opts.report_path) |rp| {
            const abs_rp = try ju.resolvePathAlloc(allocator, io, rp);
            defer allocator.free(abs_rp);
            try ju.writeFileBytes(io, abs_rp, summary.items);
        }
        if (!opts.json_events) {
            try ju.writeStdout(io, summary.items);
        }
        return 0;
    }

    // Single-project build (or single-project watch mode)
    const proj_name = if (root_mf.get("name")) |v| (if (v == .string and v.string.len > 0) v.string else "tsfg_app") else "tsfg_app";
    const emit_ov = ws_manifest.parseManifestEmitOverride(root_mf, opts.emit_targets.len > 0 or opts.emit_aot, opts.emit_tbc, opts.emit_aot, opts.aot_mode);
    const single_norm_target = args_mod.normalizeTargetName(opts.target) orelse {
        const msg = try std.fmt.allocPrint(allocator, "tsfgc build: unsupported target '{s}'\n", .{opts.target});
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    };
    const single_eff_mode = aot_mod.effectiveAotMode(single_norm_target, emit_ov.aot_mode);
    if (emit_ov.emit_aot and args_mod.isIosTarget(single_norm_target) and !args_mod.isModeAllowedForTarget(single_norm_target, single_eff_mode)) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "tsfgc build: App Store compliance violation: --target '{s}' forbids --mode '{s}' (only --mode static-obj or obj is permitted on iOS; use static AOT + .tbc/.tpak)\n",
            .{ single_norm_target, single_eff_mode },
        );
        defer allocator.free(msg);
        try ju.writeStderr(io, msg);
        return 2;
    }
    const single_prof = aot_profile.resolveProfileFromManifest(root_mf, opts.profile) catch {
        try ju.writeStderr(io, "r12-aot-profile-invalid: aotProfile in tsfg.project.json must be \"dev-hotreload\", \"release-patchable\", or \"release-lto\"\n");
        return 2;
    };
    const single_static_mod = ws_manifest.parseManifestStaticModule(root_mf) catch {
        try ju.writeStderr(io, "r12-static-module-invalid: staticModule in tsfg.project.json must be a valid C identifier [A-Za-z_][A-Za-z0-9_]*\n");
        return 2;
    };

    if (opts.watch) {
        const mf_out_rel: ?[]const u8 = if (root_mf.get("outDir")) |ov| (if (ov == .string and ov.string.len > 0) ov.string else null) else null;
        const out_dir = if (opts.out_dir) |od|
            try ju.resolvePathAlloc(allocator, io, od)
        else if (mf_out_rel) |mor|
            if (std.fs.path.isAbsolute(mor)) try allocator.dupe(u8, mor) else try std.fs.path.resolve(allocator, &.{ resolved.abs_proj, mor })
        else
            try std.fs.path.join(allocator, &.{ resolved.abs_proj, "dist" });
        const cache_dir = if (opts.cache_dir) |cd|
            try ju.resolvePathAlloc(allocator, io, cd)
        else
            try std.fs.path.join(allocator, &.{ resolved.abs_proj, ".tsfg-cache" });
        const stem_s = try ws_manifest.sanitizeArtifactStemAlloc(allocator, proj_name);
        defer allocator.free(stem_s);

        var single = [_]WorkspaceTarget{.{
            .name = try allocator.dupe(u8, proj_name),
            .rel_path = try allocator.dupe(u8, "."),
            .project_dir = try allocator.dupe(u8, resolved.abs_proj),
            .manifest_path = try allocator.dupe(u8, resolved.manifest_path),
            .out_dir = out_dir,
            .cache_dir = cache_dir,
            .out_tpkg_path = try std.fmt.allocPrint(allocator, "{s}/{s}.tpkg", .{ out_dir, stem_s }),
            .inline_manifest_json = null,
            .explicit_depends_on = try allocator.alloc([]u8, 0),
            .dep_pkg_names = try allocator.alloc([]u8, 0),
            .dep_pkg_paths = try allocator.alloc([]u8, 0),
            .emit_tbc = emit_ov.emit_tbc,
            .emit_aot = emit_ov.emit_aot,
            .aot_mode = try allocator.dupe(u8, emit_ov.aot_mode),
            .profile = try allocator.dupe(u8, single_prof.asStr()),
            .static_module = if (single_static_mod) |sm| try allocator.dupe(u8, sm) else null,
        }};
        defer single[0].deinit(allocator);
        const ord = [_]usize{0};
        return ws_watcher.runBuildWatchLoop(allocator, io, sdk, resolved.abs_proj, false, &single, &ord, opts);
    }

    var fe = fe_mod.FrontendClient.init(allocator, io, sdk);
    defer fe.deinit();
    var bridge = core_mod.CoreIrBridge.init(allocator, io, sdk);
    defer bridge.deinit();

    var outcome = buildSingleTargetWithClients(
        allocator,
        io,
        sdk,
        &fe,
        &bridge,
        resolved.abs_proj,
        resolved.manifest_path,
        manifest_raw,
        opts.out_dir,
        opts.cache_dir,
        opts,
        emit_ov.emit_tbc,
        emit_ov.emit_aot,
        emit_ov.aot_mode,
        opts.profile,
        null,
        null,
    ) catch return 2;
    defer outcome.deinit();

    if (opts.json_events) {
        try ws_watcher.emitWatchRebuiltEvent(allocator, io, &outcome, true, &.{});
        return 0;
    }

    var summary: std.ArrayListUnmanaged(u8) = .empty;
    defer summary.deinit(allocator);
    try ws_manifest.appendSingleProjectSummaryJson(&summary, allocator, &outcome, opts.timings);

    if (opts.report_path) |rp| {
        const abs_rp = try ju.resolvePathAlloc(allocator, io, rp);
        defer allocator.free(abs_rp);
        try ju.writeFileBytes(io, abs_rp, summary.items);
    }
    try ju.writeStdout(io, summary.items);
    return 0;
}
