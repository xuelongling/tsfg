// SPDX-License-Identifier: MIT

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdtemp, readFile, readdir, rm, symlink } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { resolveNodeExe } from "../../compiler/tsfg-paths.mjs";
import { TEST_GIT_EXECUTABLE } from "./test-tools.mjs";

const repository = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const windows = process.platform === "win32";

function resolveWindowsPowerShell() {
  const pwsh = spawnSync("where.exe", ["pwsh.exe"], { encoding: "utf8" });
  if (pwsh.status === 0) {
    const executable = pwsh.stdout.split(/\r?\n/).map((line) => line.trim()).find(Boolean);
    if (executable) {
      return { executable, baseArgs: ["-NoProfile", "-NonInteractive"] };
    }
  }
  const winPs = spawnSync("where.exe", ["powershell.exe"], { encoding: "utf8" });
  const located = winPs.status === 0
    ? winPs.stdout.split(/\r?\n/).map((line) => line.trim()).find(Boolean)
    : undefined;
  const fallback = path.join(
    process.env.SystemRoot ?? "C:\\Windows",
    "System32",
    "WindowsPowerShell",
    "v1.0",
    "powershell.exe",
  );
  const executable = located && existsSync(located) ? located : (existsSync(fallback) ? fallback : undefined);
  assert.ok(executable, "Windows check tests require pwsh.exe or Windows built-in powershell.exe");
  return { executable, baseArgs: ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass"] };
}

function isExternalEDriveDir(candidate) {
  if (!candidate) return false;
  const resolved = path.resolve(candidate);
  if (!/^e:\\/i.test(resolved) || !existsSync(resolved)) return false;
  const repoLower = repository.toLowerCase();
  const candLower = resolved.toLowerCase();
  return candLower !== repoLower && !candLower.startsWith(`${repoLower}\\`);
}

async function createCheckRoot(prefix) {
  const candidates = [
    tmpdir(),
    process.env.TSFG_TEMP_DIR,
    path.dirname(repository),
  ];
  const base = candidates.find(isExternalEDriveDir);
  assert.ok(base, "Windows check tests require an E-drive temporary directory outside the repository");
  return mkdtemp(path.join(path.resolve(base), prefix));
}

async function resolvePinnedNodeExecutable() {
  const launcherText = await readFile(path.join(repository, "eng/tsfg-build.cmd"), "utf8");
  const match = launcherText.match(/set "TSFG_NODE_ID=([a-f0-9]{64})"/i);
  const expectedSha = match?.[1]?.toLowerCase();
  const candidates = [...new Set([
    process.execPath,
    process.env.TSFG_LOCKED_NODE,
    resolveNodeExe(undefined),
  ].filter(Boolean))];
  for (const candidate of candidates) {
    const resolved = path.resolve(candidate);
    if (!/^e:\\/i.test(resolved) || !existsSync(resolved)) continue;
    const actualSha = createHash("sha256").update(await readFile(resolved)).digest("hex");
    if (!expectedSha || actualSha === expectedSha) return resolved;
  }
  return process.execPath;
}

async function invoke(root, mode, extra = []) {
  const gitSha = createHash("sha256").update(await readFile(TEST_GIT_EXECUTABLE)).digest("hex");
  const nodeExecutable = await resolvePinnedNodeExecutable();
  const { executable: powershell, baseArgs } = resolveWindowsPowerShell();
  return spawnSync(powershell, [
    ...baseArgs, "-File", path.join(repository, "eng/windows-check.ps1"),
    "-Mode", mode, "-Plan", "-RepositoryRoot", repository,
    "-DataRoot", root, "-CacheRoot", path.join(root, "cache"),
    "-NodePath", nodeExecutable, "-GitPath", TEST_GIT_EXECUTABLE, "-GitSha256", gitSha,
    ...extra,
  ], { cwd: repository, encoding: "utf8", env: {
    ...process.env,
    USERPROFILE: tmpdir(), APPDATA: tmpdir(), LOCALAPPDATA: tmpdir(),
    PSModuleAnalysisCachePath: path.join(tmpdir(), "powershell-module-cache"),
  } });
}

test("Windows check driver plans native host profiles without VM or release operations", { skip: !windows }, async () => {
  const root = await createCheckRoot("tsfg-check-plan-");
  try {
    const result = await invoke(root, "Integration");
    assert.equal(result.status, 0, result.stderr);
    const [directory] = await readdir(root);
    const summary = JSON.parse(await readFile(path.join(root, directory, "check-summary.json"), "utf8"));
    assert.equal(summary.status, "planned");
    assert.equal(summary.planOnly, true);
    assert.deepEqual(summary.steps.map(({ name }) => name), [
      "debug-build", "debug-test", "debug-package", "debug-runtime",
      "release-build", "release-test", "release-package", "release-runtime",
    ]);
    for (const step of summary.steps) {
      assert.equal(step.exitCode, null);
      assert.ok(step.executable.endsWith("tsfg-build.cmd"));
      assert.ok(step.arguments.includes("windows-x86_64-msvc"));
      assert.ok(!step.arguments.includes("--dev"));
    }
    for (const value of Object.values(summary.paths)) assert.match(String(value), /^E:\\/i);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test("Windows development check plans only explicit non-publishable build and test", { skip: !windows }, async () => {
  const root = await createCheckRoot("tsfg-check-dev-");
  try {
    const result = await invoke(root, "Development");
    assert.equal(result.status, 0, result.stderr);
    const [directory] = await readdir(root);
    const summary = JSON.parse(await readFile(path.join(root, directory, "check-summary.json"), "utf8"));
    assert.deepEqual(summary.steps.map(({ name }) => name), ["debug-build", "debug-test"]);
    for (const step of summary.steps) assert.ok(step.arguments.includes("--dev"));
  } finally { await rm(root, { recursive: true, force: true }); }
});

test("Windows check rejects C-drive, shell-metacharacter and redirected output paths before writes", { skip: !windows }, async () => {
  const root = await createCheckRoot("tsfg-check-paths-");
  try {
    const redirect = path.join(root, "redirect");
    await symlink(process.env.SystemRoot, redirect, "junction");
    for (const target of ["C:\\tsfg-must-not-create", `${root}&invalid`, path.join(redirect, "tsfg-must-not-create")]) {
      const result = await invoke(target, "Quick");
      assert.equal(result.status, 2, result.stderr);
      assert.match(result.stderr, /absolute E-drive|Reparse-point/);
    }
    assert.deepEqual(await readdir(root), ["redirect"]);
  } finally { await rm(root, { recursive: true, force: true }); }
});
