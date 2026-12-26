// SPDX-License-Identifier: MIT
// Native Build System Descriptors (`cmake/tsfgConfig.cmake`, `lib/pkgconfig/tsfg.pc`,
// `zig/tsfg_sdk.zig`) and standard `SHA256SUMS.txt` generator for split tsfg SDKs (P2 1.2).
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';

/**
 * Render a relocatable `cmake/tsfgConfig.cmake` exposing:
 *   - `tsfg::runtime_static`
 *   - `tsfg::runtime_shared` (when present)
 *   - `TSFG_INCLUDE_DIR`, `TSFG_LIB_DIR`, `TSFG_BIN_DIR`, `TSFG_TSFGC_EXECUTABLE`, `TSFG_VERSION`
 * @param {{ platform: 'windows' | 'linux' | 'macos', arch?: string, version?: string }} opts
 */
export function renderCmakeConfig(opts) {
  const version = opts.version ?? '1.0.0';
  const isWin = opts.platform === 'windows';
  const isMac = opts.platform === 'macos';
  const staticName = isWin ? 'tsfg_runtime.lib' : 'libtsfg_runtime.a';
  const sharedName = isWin ? 'tsfg_runtime.dll' : isMac ? 'libtsfg_runtime.dylib' : 'libtsfg_runtime.so';
  const sharedDir = isWin ? 'bin' : 'lib';
  const exeExt = isWin ? '.exe' : '';
  const defaultStaticLibs = isWin
    ? 'kernel32;advapi32;bcrypt;ntdll;ws2_32'
    : isMac
      ? ''
      : 'm;dl;pthread';

  return `# SPDX-License-Identifier: MIT
# Relocatable CMake package configuration for tsfg Binary SDK (${version}, ${opts.platform}-${opts.arch ?? (isMac ? 'arm64' : 'x64')}).
get_filename_component(_tsfg_sdk_root "\${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)

set(TSFG_VERSION "${version}")
set(TSFG_SDK_ROOT "\${_tsfg_sdk_root}")
set(TSFG_INCLUDE_DIR "\${_tsfg_sdk_root}/include")
set(TSFG_LIB_DIR "\${_tsfg_sdk_root}/lib")
set(TSFG_BIN_DIR "\${_tsfg_sdk_root}/bin")
set(TSFG_STDLIB_DIR "\${_tsfg_sdk_root}/stdlib")
set(TSFG_TSFGC_EXECUTABLE "\${_tsfg_sdk_root}/bin/tsfgc${exeExt}")
set(TSFG_FRONTEND_EXECUTABLE "\${_tsfg_sdk_root}/bin/tsfg-frontend${exeExt}")

# Optional cross-target static runtime matrix lookup (set TSFG_RUNTIME_TARGETS_DIR or extract under <sdk>/runtime-targets)
set(_tsfg_matrix_root "")
if(DEFINED TSFG_RUNTIME_TARGETS_DIR AND EXISTS "\${TSFG_RUNTIME_TARGETS_DIR}")
  set(_tsfg_matrix_root "\${TSFG_RUNTIME_TARGETS_DIR}")
elseif(DEFINED ENV{TSFG_RUNTIME_TARGETS_DIR} AND EXISTS "\$ENV{TSFG_RUNTIME_TARGETS_DIR}")
  set(_tsfg_matrix_root "\$ENV{TSFG_RUNTIME_TARGETS_DIR}")
elseif(EXISTS "\${_tsfg_sdk_root}/runtime-targets")
  set(_tsfg_matrix_root "\${_tsfg_sdk_root}/runtime-targets")
endif()

set(_tsfg_is_wasm FALSE)
if(EMSCRIPTEN OR CMAKE_SYSTEM_NAME STREQUAL "Emscripten" OR CMAKE_SYSTEM_PROCESSOR MATCHES "^wasm32")
  set(_tsfg_is_wasm TRUE)
endif()

set(_tsfg_target_slug "")
set(_tsfg_target_lib_name "libtsfg_runtime.a")
if(_tsfg_is_wasm)
  if(TSFG_WASM_SHARED)
    set(_tsfg_target_slug "wasm32-web-shared")
  else()
    set(_tsfg_target_slug "wasm32-web-single")
  endif()
elseif(ANDROID)
  set(_tsfg_target_slug "android-arm64")
elseif(APPLE)
  if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
    if(CMAKE_OSX_SYSROOT MATCHES "Simulator|iphonesimulator" OR CMAKE_SYSTEM_PROCESSOR MATCHES "x86_64")
      set(_tsfg_target_slug "ios-arm64-sim")
    else()
      set(_tsfg_target_slug "ios-arm64")
    endif()
  else()
    set(_tsfg_target_slug "macos-arm64")
  endif()
elseif(WIN32)
  set(_tsfg_target_slug "windows-x64")
  set(_tsfg_target_lib_name "tsfg_runtime.lib")
elseif(CMAKE_SYSTEM_NAME STREQUAL "OHOS")
  set(_tsfg_target_slug "ohos-arm64")
elseif(CMAKE_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64|ARM64)")
  set(_tsfg_target_slug "linux-arm64")
else()
  set(_tsfg_target_slug "linux-x64")
endif()

set(_tsfg_static_lib "\${TSFG_LIB_DIR}/${staticName}")
if(_tsfg_matrix_root AND _tsfg_target_slug AND EXISTS "\${_tsfg_matrix_root}/lib/\${_tsfg_target_slug}/\${_tsfg_target_lib_name}")
  set(_tsfg_static_lib "\${_tsfg_matrix_root}/lib/\${_tsfg_target_slug}/\${_tsfg_target_lib_name}")
endif()

if(NOT TARGET tsfg::runtime_static)
  add_library(tsfg::runtime_static STATIC IMPORTED)
  set_target_properties(tsfg::runtime_static PROPERTIES
    IMPORTED_LOCATION "\${_tsfg_static_lib}"
    INTERFACE_INCLUDE_DIRECTORIES "\${TSFG_INCLUDE_DIR}"
  )
  if(ANDROID)
    # Android 15+ requires 16 KB ELF PT_LOAD alignment; Bionic libc includes pthread.
    set_target_properties(tsfg::runtime_static PROPERTIES
      INTERFACE_LINK_LIBRARIES "m;dl;log"
      INTERFACE_LINK_OPTIONS "-Wl,-z,max-page-size=16384,-z,common-page-size=16384"
    )
  elseif(APPLE)
    # Darwin libSystem provides libc, libm, libdl, and pthreads automatically.
    set_target_properties(tsfg::runtime_static PROPERTIES
      INTERFACE_LINK_LIBRARIES ""
    )
  elseif(_tsfg_is_wasm)
    # Wasm32 freestanding runtime requires no POSIX host libraries (skip m;dl;pthread).
    set_target_properties(tsfg::runtime_static PROPERTIES
      INTERFACE_LINK_LIBRARIES ""
    )
  elseif(WIN32)
    set_target_properties(tsfg::runtime_static PROPERTIES
      INTERFACE_LINK_LIBRARIES "kernel32;advapi32;bcrypt;ntdll;ws2_32"
    )
  else()
    set_target_properties(tsfg::runtime_static PROPERTIES
      INTERFACE_LINK_LIBRARIES "${defaultStaticLibs}"
    )
  endif()
endif()

if(NOT TARGET tsfg::runtime_shared AND EXISTS "\${_tsfg_sdk_root}/${sharedDir}/${sharedName}")
  add_library(tsfg::runtime_shared SHARED IMPORTED)
  set_target_properties(tsfg::runtime_shared PROPERTIES
    IMPORTED_LOCATION "\${_tsfg_sdk_root}/${sharedDir}/${sharedName}"
    INTERFACE_INCLUDE_DIRECTORIES "\${TSFG_INCLUDE_DIR}"
  )
${isWin ? `  if(EXISTS "\${TSFG_LIB_DIR}/tsfg_runtime.dll.lib")
    set_target_properties(tsfg::runtime_shared PROPERTIES
      IMPORTED_IMPLIB "\${TSFG_LIB_DIR}/tsfg_runtime.dll.lib"
    )
  endif()
` : ''}endif()

if(NOT TARGET tsfg::runtime)
  add_library(tsfg::runtime ALIAS tsfg::runtime_static)
endif()

set(tsfg_FOUND TRUE)
`;
}

/**
 * Render `cmake/tsfgConfigVersion.cmake` supporting SameMajorVersion compatibility checks.
 * @param {string} [version]
 */
export function renderCmakeConfigVersion(version = '1.0.0') {
  const major = String(version).split('.')[0] || '1';
  return `# SPDX-License-Identifier: MIT
set(PACKAGE_VERSION "${version}")
if(PACKAGE_FIND_VERSION_MAJOR EQUAL ${major} AND NOT PACKAGE_VERSION VERSION_LESS PACKAGE_FIND_VERSION)
  set(PACKAGE_VERSION_COMPATIBLE TRUE)
  if(PACKAGE_VERSION VERSION_EQUAL PACKAGE_FIND_VERSION)
    set(PACKAGE_VERSION_EXACT TRUE)
  endif()
else()
  set(PACKAGE_VERSION_COMPATIBLE FALSE)
endif()
`;
}

/**
 * Render a relocatable pkg-config descriptor (`lib/pkgconfig/tsfg.pc`).
 * @param {{ platform: 'windows' | 'linux' | 'macos', version?: string }} opts
 */
export function renderPkgConfig(opts) {
  const version = opts.version ?? '1.0.0';
  const libsLine = opts.platform === 'windows'
    ? '-L${libdir} -ltsfg_runtime'
    : '-L${libdir} -Wl,-rpath,${libdir} -ltsfg_runtime';
  const libsPrivate = opts.platform === 'windows'
    ? '-lkernel32 -ladvapi32 -lbcrypt -lntdll -lws2_32'
    : opts.platform === 'macos'
      ? ''
      : '-lm -ldl -lpthread';
  return `# SPDX-License-Identifier: MIT
prefix=\${pcfiledir}/../..
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include
bindir=\${prefix}/bin

Name: tsfg
Description: TypeScript for Games static runtime and bytecode/AOT SDK
Version: ${version}
Libs: ${libsLine}
${libsPrivate ? `Libs.private: ${libsPrivate}\n` : ''}Cflags: -I\${includedir}
`;
}

/**
 * Render a Zig 0.17.1 build integration helper (`zig/tsfg_sdk.zig`).
 * @param {{ platform: 'windows' | 'linux' | 'macos', version?: string }} opts
 */
export function renderZigSdkHelper(opts) {
  const version = opts.version ?? '1.0.0';
  return `// SPDX-License-Identifier: MIT
//! Zig 0.17.1 integration helper for the tsfg Binary SDK (${version}).
//! Import via \`@import("tsfg_sdk.zig")\` from your \`build.zig\` to wire headers and
//! self-contained \`tsfg_runtime\` static archives for host and cross-compilation targets.
//!
//! Linux GLIBC Baseline Note:
//! Prebuilt Linux archives (\`linux-x64\`, \`linux-arm64\`) target Debian 12 GLIBC 2.36.
//! When cross-compiling with Zig 0.17.1, pin \`-Dtarget=x86_64-linux-gnu.2.36\` or
//! \`-Dtarget=aarch64-linux-gnu.2.36\` (omitting \`.2.36\` defaults to Zig's newer GLIBC
//! baseline and can trigger undefined-symbol mismatches such as \`arc4random_buf\`).
//! Standard Linux \`musl\` targets (\`*-linux-musl\`) are rejected explicitly here because
//! GLIBC 2.36 archives are ABI-incompatible with musl libc.
const std = @import("std");

pub const version = "${version}";
pub const linux_glibc_baseline = "2.36";

pub const LinkOptions = struct {
    /// Optional path to the extracted \`tsfg-sdk-*\` root directory.
    sdk_root: []const u8,
    /// Optional path to an extracted \`tsfg-runtime-targets-*\` matrix directory for cross targets.
    runtime_matrix_root: ?[]const u8 = null,
    /// When true, links system libraries needed by the static runtime (\`m\`, \`dl\`, \`pthread\`/\`log\` / Win32).
    link_system_libs: bool = true,
};

pub fn targetSlug(target: std.Target) []const u8 {
    if (target.cpu.arch == .wasm32) {
        return if (std.Target.wasm.featureSetHas(target.cpu.features, .atomics))
            "wasm32-web-shared"
        else
            "wasm32-web-single";
    }
    return switch (target.os.tag) {
        .windows => if (target.cpu.arch == .aarch64) "windows-arm64" else "windows-x64",
        .macos => if (target.cpu.arch == .aarch64) "macos-arm64" else "macos-x64",
        .ios => if (target.abi == .simulator) "ios-arm64-sim" else "ios-arm64",
        .linux => blk: {
            if (target.abi.isAndroid()) break :blk "android-arm64";
            if (target.abi.isOpenHarmony()) break :blk "ohos-arm64";
            if (target.abi.isMusl()) {
                if (target.cpu.arch == .aarch64) break :blk "linux-arm64-musl";
                break :blk "linux-x64-musl";
            }
            if (target.cpu.arch == .aarch64) break :blk "linux-arm64";
            break :blk "linux-x64";
        },
        else => "linux-x64",
    };
}

pub fn staticLibFilename(target: std.Target) []const u8 {
    return if (target.os.tag == .windows) "tsfg_runtime.lib" else "libtsfg_runtime.a";
}

/// Apply mandatory Android 15+ 16 KB ELF \`PT_LOAD\` page alignment to a Zig compile step.
pub fn configureAndroid16KbPageAlignment(compile: *std.Build.Step.Compile) void {
    const target = compile.root_module.resolved_target orelse return;
    if (target.result.os.tag == .linux and target.result.abi.isAndroid()) {
        compile.link_z_max_page_size = 16384;
        compile.link_z_common_page_size = 16384;
    }
}

/// Attach \`include/\` and the matching static \`tsfg_runtime\` library to a Zig \`std.Build.Module\`.
/// On Linux targets, pass \`-Dtarget=x86_64-linux-gnu.2.36\` or \`-Dtarget=aarch64-linux-gnu.2.36\`
/// to match the prebuilt Debian 12 GLIBC 2.36 static runtime archive.
pub fn addTsfgRuntime(b: *std.Build, module: *std.Build.Module, opts: LinkOptions) void {
    const target = (module.resolved_target orelse b.graph.host).result;
    if (target.os.tag == .linux and target.abi.isMusl() and !target.abi.isOpenHarmony()) {
        @panic("tsfg_sdk.zig: linux-musl targets (e.g. aarch64-linux-musl) are incompatible with prebuilt GLIBC 2.36 libtsfg_runtime.a; use -Dtarget=aarch64-linux-gnu.2.36 (or x86_64-linux-gnu.2.36) or compile runtime/ from source for musl");
    }

    const inc = b.pathJoin(&.{ opts.sdk_root, "include" });
    module.addIncludePath(.{ .cwd_relative = inc });

    const lib_name = staticLibFilename(target);
    const lib_path = if (opts.runtime_matrix_root) |mroot|
        b.pathJoin(&.{ mroot, "lib", targetSlug(target), lib_name })
    else
        b.pathJoin(&.{ opts.sdk_root, "lib", lib_name });
    module.addObjectFile(.{ .cwd_relative = lib_path });

    if (opts.link_system_libs and target.cpu.arch != .wasm32) {
        if (target.os.tag == .windows) {
            module.linkSystemLibrary("kernel32", .{});
            module.linkSystemLibrary("advapi32", .{});
            module.linkSystemLibrary("bcrypt", .{});
            module.linkSystemLibrary("ntdll", .{});
            module.linkSystemLibrary("ws2_32", .{});
        } else {
            module.link_libc = true;
            if (target.os.tag == .linux) {
                module.linkSystemLibrary("m", .{});
                module.linkSystemLibrary("dl", .{});
                if (target.abi.isAndroid()) {
                    module.linkSystemLibrary("log", .{});
                } else {
                    module.linkSystemLibrary("pthread", .{});
                }
            }
            // macOS & iOS link libSystem via link_libc (no separate -lm/-ldl/-lpthread needed).
        }
    }
}
`;
}

/**
 * Write `cmake/tsfgConfig.cmake`, `cmake/tsfgConfigVersion.cmake`, `lib/pkgconfig/tsfg.pc`,
 * and `zig/tsfg_sdk.zig` into `sdkDir`.
 * @param {string} sdkDir
 * @param {{ platform: 'windows' | 'linux' | 'macos', arch?: string, version?: string }} opts
 */
export async function stageNativeBuildDescriptors(sdkDir, opts) {
  const cmakeDir = path.join(sdkDir, 'cmake');
  const pcDir = path.join(sdkDir, 'lib', 'pkgconfig');
  const zigDir = path.join(sdkDir, 'zig');
  await Promise.all([
    mkdir(cmakeDir, { recursive: true }),
    mkdir(pcDir, { recursive: true }),
    mkdir(zigDir, { recursive: true }),
  ]);
  await Promise.all([
    writeFile(path.join(cmakeDir, 'tsfgConfig.cmake'), renderCmakeConfig(opts), 'utf8'),
    writeFile(path.join(cmakeDir, 'tsfgConfigVersion.cmake'), renderCmakeConfigVersion(opts.version ?? '1.0.0'), 'utf8'),
    writeFile(path.join(pcDir, 'tsfg.pc'), renderPkgConfig(opts), 'utf8'),
    writeFile(path.join(zigDir, 'tsfg_sdk.zig'), renderZigSdkHelper(opts), 'utf8'),
  ]);
  return [
    'cmake/tsfgConfig.cmake',
    'cmake/tsfgConfigVersion.cmake',
    'lib/pkgconfig/tsfg.pc',
    'zig/tsfg_sdk.zig',
  ];
}

/**
 * Compute and write standard GNU coreutils-compatible `SHA256SUMS.txt` (`<hex>  <filename>\n`).
 * @param {string} outFile
 * @param {string[]} artifactPaths
 * @param {{ baseDir?: string }} [opts]
 */
export async function writeSha256Sums(outFile, artifactPaths, opts = {}) {
  const baseDir = opts.baseDir ? path.resolve(opts.baseDir) : null;
  const rows = [];
  for (const p of artifactPaths) {
    if (!p || !existsSync(p)) continue;
    const raw = await readFile(p);
    const hex = createHash('sha256').update(raw).digest('hex');
    const name = baseDir
      ? path.relative(baseDir, path.resolve(p)).split(path.sep).join('/')
      : path.basename(p);
    rows.push({ name, hex, bytes: raw.length });
  }
  rows.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
  const text = rows.map((r) => `${r.hex}  ${r.name}\n`).join('');
  await mkdir(path.dirname(outFile), { recursive: true });
  await writeFile(outFile, text, 'utf8');
  return { outFile, entries: rows };
}
