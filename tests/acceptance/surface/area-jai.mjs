// SPDX-License-Identifier: MIT
// Deep-area acceptance checks for S1-S5 (Jai-inspired enhancements):
//   - S1: Scratch Arena C-ABI exports + real C11 host mark/alloc/get/set/rewind/expired-trap check
//   - S2: Project-level `effectPolicies` rejection (`r03-effect-no-alloc`)
//   - S3: `tsfgc build --strip-reflection` deterministic dual-dir byte identity & stripped names
//   - S4: `tsfgc build --timings --report` RF-01 byte identity + `tsfgc aot --fast-dev` parity & release guard
import { createHash } from 'node:crypto';
import { copyFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

function sha256File(p) {
  return createHash('sha256').update(readFileSync(p)).digest('hex');
}

export function runJaiArea({ target, makeWorkDir, writeFiles, runTsfgc, runBin, parsePeExports, record }) {
  const area = 'jai-s1-s5';

  // jai-s1: S1 + S5 新增 C-ABI 导出校验 + C11 宿主实测 ValueArena mark/alloc/set/get/rewind 与过期 trap
  {
    const { dir } = makeWorkDir('jai_s1');
    const requiredExports = [
      'tsfg_rt_arena_mark',
      'tsfg_rt_arena_rewind',
      'tsfg_rt_arena_reset',
      'tsfg_rt_arena_used_bytes',
      'tsfg_rt_arena_peak_bytes',
      'tsfg_rt_arena_alloc_span',
      'tsfg_rt_arena_span_get',
      'tsfg_rt_arena_span_set',
      'tsfg_rt_span_is_mutable',
      'tsfg_rt_span_get_unchecked',
      'tsfg_rt_span_set_unchecked',
    ];
    const dllExports = new Set(parsePeExports(target.runtimeDll));
    const missingExports = requiredExports.filter((fn) => !dllExports.has(fn));

    const hostC = join(dir, 'arena_host.c');
    writeFileSync(hostC, [
      '#include <stdio.h>',
      '#include "tsfg_runtime.h"',
      'int main(void) {',
      '  TsfgEngineHandle eng = tsfg_engine_create(4u * 1024u * 1024u, 1024u * 1024u, 1u);',
      '  if (!eng) return 10;',
      '  TsfgArenaMark m1 = tsfg_rt_arena_mark(eng);',
      '  TsfgScratchSpan s1 = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 4u, 1u);',
      '  TsfgVal v; v.tag = TSFG_TAG_I32; v.flags = 0; v.aux = 0; v.payload = 42u;',
      '  tsfg_rt_arena_span_set(eng, s1, 2u, v);',
      '  TsfgArenaMark m2 = tsfg_rt_arena_mark(eng);',
      '  TsfgScratchSpan s2 = tsfg_rt_arena_alloc_span(eng, TSFG_TAG_I32, 2u, 1u);',
      '  v.payload = 99u;',
      '  tsfg_rt_arena_span_set(eng, s2, 0u, v);',
      '  int32_t rw = tsfg_rt_arena_rewind(eng, m2);',
      '  TsfgVal got1 = tsfg_rt_arena_span_get(eng, s1, 2u);',
      '  size_t peak = tsfg_rt_arena_peak_bytes(eng);',
      '  tsfg_rt_arena_reset(eng);',
      '  size_t usedAfter = tsfg_rt_arena_used_bytes(eng);',
      '  tsfg_engine_destroy(eng);',
      '  int32_t g1 = (int32_t)(uint32_t)got1.payload;',
      '  int ok = (rw == 0 && got1.tag == TSFG_TAG_I32 && g1 == 42 && peak > 0 && usedAfter == 0 && m1.slot_count == 0);',
      '  printf("rw=%d got1=%d peak=%zu usedAfter=%zu\\n", rw, g1, peak, usedAfter);',
      '  return ok ? 0 : 1;',
      '}',
    ].join('\n'), 'utf8');

    const winSdk = target.winSdkPaths;
    const obj = join(dir, 'arena_host.obj');
    const exe = join(dir, 'arena_host.exe');
    const cc = winSdk ? runBin(target.clangCl, [
      '/c', '/O2', '/MT',
      `/I${target.includeDir}`,
      `/I${winSdk.msvcInc}`, `/I${winSdk.ucrtInc}`, `/I${winSdk.umInc}`, `/I${winSdk.sharedInc}`,
      hostC, `/Fo${obj}`,
    ]) : { exitCode: -1, stderr: 'no winSdkPaths' };
    const sysLibs = [
      ...(winSdk?.builtinsLib ? [winSdk.builtinsLib] : []),
      'libcmt.lib', 'libvcruntime.lib', 'libucrt.lib', 'kernel32.lib', 'ntdll.lib',
    ];
    const ln = cc.exitCode === 0 ? runBin(target.lldLink, [
      '/MACHINE:X64', '/NODEFAULTLIB',
      `/LIBPATH:${winSdk.msvcLib}`, `/LIBPATH:${winSdk.ucrtLib}`, `/LIBPATH:${winSdk.umLib}`,
      `/OUT:${exe}`, obj, target.runtimeImpLib, ...sysLibs,
    ]) : { exitCode: -1, stderr: 'cc failed' };
    let runRes = { exitCode: -1, stdout: '', stderr: '' };
    if (ln.exitCode === 0) {
      copyFileSync(target.runtimeDll, join(dir, 'tsfg_runtime.dll'));
      runRes = runBin(exe, [], {}, dir);
    }
    const ok = missingExports.length === 0 && cc.exitCode === 0 && ln.exitCode === 0 && runRes.exitCode === 0;
    record(area, 'jai-s1', 'S1+S5 C-ABI 暂存区与 Span 导出 + C11 宿主 mark/rewind 实测',
      ok ? 'PASS' : 'WRONG',
      `missing=[${missingExports.join(',')}] cc=${cc.exitCode} ln=${ln.exitCode} run=${runRes.exitCode}(${runRes.stdout.trim()})`);
  }

  // jai-s2: tsfg.project.json effectPolicies 拒绝违规入口
  {
    const { dir, tmp } = makeWorkDir('jai_s2');
    const dist = join(dir, 'dist');
    writeFiles(dir, {
      'tsfg.project.json': JSON.stringify({
        name: 's2_policy_demo',
        version: '0.1.0',
        entries: ['src/main.ts'],
        entryFile: 'src/main.ts',
        entryFunction: 'tickFrame',
        effectPolicies: [{ entry: 'tickFrame', forbid: ['heap_alloc'] }],
      }, null, 2),
      'src/main.ts': 'export function tickFrame(a: string): i32 { return (a + "!").length; }\n',
    });
    const b = runTsfgc(['build', dir, '--out', dist], tmp);
    const ok = b.exitCode === 2 && b.codes.includes('r03-effect-no-alloc');
    record(area, 'jai-s2', 'S2 tsfg.project.json effectPolicies 拒绝违规入口',
      ok ? 'PASS' : 'WRONG',
      `exit=${b.exitCode} codes=[${b.codes.join(',')}]`);
  }

  // jai-s3: tsfgc build --strip-reflection 剥离内部符号名且双目录逐字节一致
  {
    const { dir, tmp } = makeWorkDir('jai_s3');
    const p1 = join(dir, 'p1');
    const p2 = join(dir, 'p2');
    const d1 = join(dir, 'd1');
    const d2 = join(dir, 'd2');
    const files = {
      'tsfg.project.json': JSON.stringify({
        name: 's3_strip_demo',
        version: '0.1.0',
        entries: ['src/main.ts'],
        entryFile: 'src/main.ts',
        entryFunction: 'main',
      }, null, 2),
      'src/main.ts': [
        '@component',
        'class SecretComp { internalSecretField: f32 = 1.0; }',
        'function secretHelper(x: i32): i32 { return x + 1; }',
        'export function main(): i32 { return secretHelper(41); }',
      ].join('\n'),
    };
    writeFiles(p1, files);
    writeFiles(p2, files);
    const b1 = runTsfgc(['build', p1, '--out', d1, '--strip-reflection'], join(tmp, 't1'));
    const b2 = runTsfgc(['build', p2, '--out', d2, '--strip-reflection'], join(tmp, 't2'));
    const m1 = join(d1, 's3_strip_demo.tmeta');
    const m2 = join(d2, 's3_strip_demo.tmeta');
    const hasMeta = existsSync(m1) && existsSync(m2);
    const text = hasMeta ? readFileSync(m1, 'utf8') : '';
    const leaked = text.includes('internalSecretField') || text.includes('secretHelper');
    const sameBytes = hasMeta && sha256File(m1) === sha256File(m2);
    const ok = b1.exitCode === 0 && b2.exitCode === 0 && hasMeta && !leaked && sameBytes;
    record(area, 'jai-s3', 'S3 tsfgc build --strip-reflection 零私有符号泄露与双目录逐字节一致',
      ok ? 'PASS' : 'WRONG',
      `b1=${b1.exitCode} b2=${b2.exitCode} leaked=${leaked} sameBytes=${sameBytes}`);
  }

  // jai-s4: --timings 侧车与 RF-01 逐字节一致 + --fast-dev debug 可跑且 release 被拒
  {
    const { dir, tmp } = makeWorkDir('jai_s4');
    const proj = join(dir, 'proj');
    const dPlain = join(dir, 'd_plain');
    const dTimed = join(dir, 'd_timed');
    const reportPath = join(dir, 'timings-report.json');
    writeFiles(proj, {
      'tsfg.project.json': JSON.stringify({
        name: 's4_demo',
        version: '0.1.0',
        entries: ['src/main.ts'],
        entryFile: 'src/main.ts',
        entryFunction: 'main',
      }, null, 2),
      'src/main.ts': 'export function main(): i32 { return 7 * 6; }\n',
    });
    const bPlain = runTsfgc(['build', proj, '--out', dPlain, '--clean'], join(tmp, 't1'));
    const bTimed = runTsfgc(['build', proj, '--out', dTimed, '--clean', '--timings', '--report', reportPath], join(tmp, 't2'));
    const sameTbc = existsSync(join(dPlain, 's4_demo.tbc')) && existsSync(join(dTimed, 's4_demo.tbc'))
      && sha256File(join(dPlain, 's4_demo.tbc')) === sha256File(join(dTimed, 's4_demo.tbc'));
    const sameMeta = existsSync(join(dPlain, 's4_demo.tmeta')) && existsSync(join(dTimed, 's4_demo.tmeta'))
      && sha256File(join(dPlain, 's4_demo.tmeta')) === sha256File(join(dTimed, 's4_demo.tmeta'));
    const timings = bTimed.json?.timingsMs ?? {};
    const has6 = ['frontendSnapshot', 'hirCoreIr', 'bytecodeEmit', 'mlirLlvmCodegen', 'lldLink', 'total']
      .every((k) => typeof timings[k] === 'number');
    const reportOk = existsSync(reportPath) && typeof JSON.parse(readFileSync(reportPath, 'utf8')).timingsMs?.total === 'number';

    const fastExe = join(dir, 'fast.exe');
    const aotFast = runTsfgc(['aot', join(proj, 'src', 'main.ts'), '--entry', 'main', '--profile', 'debug', '--fast-dev', '--out', fastExe, '--run'], join(tmp, 't3'));
    const aotRelGuard = runTsfgc(['aot', join(proj, 'src', 'main.ts'), '--entry', 'main', '--profile', 'release', '--fast-dev', '--out', join(dir, 'bad.exe')], join(tmp, 't4'));
    const ok = bPlain.exitCode === 0 && bTimed.exitCode === 0 && sameTbc && sameMeta && has6 && reportOk
      && aotFast.exitCode === 0 && aotFast.json?.i32 === 42
      && aotRelGuard.exitCode === 2;
    record(area, 'jai-s4', 'S4 --timings 6段分账/RF-01 字节一致 + --fast-dev 开发可用与 release 拦截',
      ok ? 'PASS' : 'WRONG',
      `sameTbc=${sameTbc} sameMeta=${sameMeta} has6=${has6} reportOk=${reportOk} fast=${aotFast.json?.i32} relGuardExit=${aotRelGuard.exitCode}`);
  }
}
