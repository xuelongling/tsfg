// SPDX-License-Identifier: MIT
// R13 Release Binary Security, ELF64 Dependency/GLIBC Baseline, and Native ISA Static Disassembly Auditor:
//   1. Pure Node.js ELF64 binary parser inspecting header, architecture, `DT_NEEDED`, and `.gnu.version_r`
//      (`SHT_GNU_verneed` / `Elf64_Verneed` + `Elf64_Vernaux`) to enforce:
//        - ZERO compiler/LLVM/MLIR/Clang/TypeScript/JS-VM/Windows-CRT dependencies
//        - All `GLIBC_*` versioned symbols within the R13 Debian 12 baseline (`<= GLIBC_2.36`, zero `GLIBC_PRIVATE`)
//   2. Pure Node.js Unix static archive (`.a`) verifier
//   3. Native x86-64 static disassembly auditor powered by locked `llvm-objdump`:
//        - Baseline `x86-64-v2` runtime binaries & AOT `<sym>_v2` entry points: ZERO VEX (`0xC4`/`0xC5`),
//          ZERO EVEX (`0x62`), ZERO AVX/AVX2/AVX-512/YMM/ZMM/FMA instructions
//        - Dual-ISA `<sym>_avx2` AOT entry points: genuine AVX2 YMM (`v*` + `ymm*`) emitted with
//          ZERO EVEX/AVX-512 (`zmm*`) and ZERO implicit FMA (`vfmadd*`/`vfmsub*`/`vfnmadd*`/`vfnmsub*`)
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { resolveLlvmObjdumpExe } from '../../compiler/tsfg-paths.mjs';

export const R13_LINUX_GLIBC_BASELINE = '2.36';

export const FORBIDDEN_ELF_DEPENDENCY_TOKENS = Object.freeze([
  { name: 'llvm', re: /llvm/i },
  { name: 'mlir', re: /mlir/i },
  { name: 'clang', re: /clang/i },
  { name: 'tsfg_core_ir', re: /tsfg[_-]core[_-]ir/i },
  { name: 'tsfg_frontend', re: /tsfg[_-]frontend/i },
  { name: 'go_runtime', re: /\blibgo\b|libgo\.|go-runtime/i },
  { name: 'typescript', re: /typescript|tsserver|tsc\.js/i },
  { name: 'js_vm', re: /quickjs|\bv8\b|hermes|\bnode\b|libnode/i },
  { name: 'windows_crt', re: /kernel32|msvcrt|ucrtbase|ntdll/i },
]);

const PT_LOAD = 1;
const PT_DYNAMIC = 2;
const SHT_DYNAMIC = 6;
const SHT_GNU_VERNEED = 0x6ffffffe;
const DT_NULL = 0n;
const DT_NEEDED = 1n;
const DT_STRTAB = 5n;
const DT_STRSZ = 10n;
const DT_VERNEED = 0x6ffffffen;
const DT_VERNEEDNUM = 0x6fffffffn;

const SEGMENT_PREFIX_BYTES = new Set(['26', '2e', '36', '3e', '64', '65']);
const NON_AVX_V_MNEMONICS = new Set([
  'verr', 'verw', 'vmcall', 'vmclear', 'vmfunc', 'vmlaunch',
  'vmptrld', 'vmptrst', 'vmread', 'vmresume', 'vmwrite', 'vmxoff', 'vmxon',
]);
const FMA_MNEMONIC_RE = /^(?:v?fmadd|v?fmsub|v?fnmadd|v?fnmsub)/i;
const AARCH64_FMA_MNEMONIC_RE = /^(?:fmadd|fmsub|fnmadd|fnmsub|fmla|fmls|fmlal|fmlsl|fmlal2|fmlsl2|fmlalb|fmlalt|fmlslb|fmlslt|fcmla|bfmla|bfmls)$/i;
const AARCH64_SVE_MNEMONIC_RE = /^(?:whilel[teso]|whileg[te]|whileh[is]|whilewr|whilerw|ptrue|pfalse|punpklo|punpkhi|rdvl|addvl|addpl|cnt[bhwd]|inc[bhwd]|dec[bhwd]|sqinc[bhwd]|uqinc[bhwd]|sqdec[bhwd]|uqdec[bhwd]|compact|lasta|lastb|clasta|clastb|faddv|saddv|uaddv|andv|eorv|orv|ptest|pfirst|pnext|setffr|rdffr|wrffr)$/i;
const AARCH64_SVE_REG_RE = /\bz(?:[0-9]|[12][0-9]|3[01])(?:\.[bhsdq])?\b|\bp(?:[0-9]|1[0-5])(?:\.[bhsdq]|\/[mz])\b/i;
const GLIBC_VERSION_RE = /^GLIBC_(\d+(?:\.\d+)*)$/;

function readCString(buf, start, limit) {
  if (start < 0 || start >= limit || start >= buf.length) return '';
  let end = start;
  const max = Math.min(limit, buf.length);
  while (end < max && buf[end] !== 0) end++;
  return buf.subarray(start, end).toString('utf8');
}

/**
 * Compare two dotted numeric GLIBC version strings (e.g. `'2.2.5'`, `'2.28'`, `'2.36'`).
 * Returns negative if `a < b`, 0 if equal, positive if `a > b`.
 * @param {string} a
 * @param {string} b
 */
export function compareGlibcVersions(a, b) {
  const pa = String(a).replace(/^GLIBC_/, '').split('.').map((n) => Number.parseInt(n, 10) || 0);
  const pb = String(b).replace(/^GLIBC_/, '').split('.').map((n) => Number.parseInt(n, 10) || 0);
  const len = Math.max(pa.length, pb.length);
  for (let i = 0; i < len; i++) {
    const da = pa[i] ?? 0;
    const db = pb[i] ?? 0;
    if (da !== db) return da - db;
  }
  return 0;
}

function findForbiddenTokens(depName) {
  const hits = [];
  for (const rule of FORBIDDEN_ELF_DEPENDENCY_TOKENS) {
    if (rule.re.test(depName)) hits.push(rule.name);
  }
  return hits;
}

function mapElfVaddrToFile(ptLoads, vaddr, bufLen) {
  for (const seg of ptLoads) {
    if (vaddr >= seg.vaddr && vaddr < seg.vaddr + seg.filesz) {
      const off = seg.offset + (vaddr - seg.vaddr);
      if (off >= bufLen) return null;
      return { off, segEnd: Math.min(bufLen, seg.offset + seg.filesz) };
    }
  }
  return null;
}

function parseVerneedBuffer(buf, vnStart, vnEnd, maxEntries, strOff, strEnd, label, maxGlibc, verneed, glibcVersionSet, glibcViolations) {
  const strSize = Math.max(0, strEnd - strOff);
  let cursor = vnStart;
  for (let idx = 0; idx < maxEntries && cursor + 16 <= vnEnd; idx++) {
    const vnCnt = Math.min(buf.readUInt16LE(cursor + 2), 4096);
    const vnFileOff = buf.readUInt32LE(cursor + 4);
    const vnAux = buf.readUInt32LE(cursor + 8);
    const vnNext = buf.readUInt32LE(cursor + 12);
    const fileName = vnFileOff < strSize
      ? readCString(buf, strOff + vnFileOff, strEnd)
      : '';
    /** @type {string[]} */
    const versions = [];
    let auxCursor = cursor + vnAux;
    for (let a = 0; a < vnCnt && auxCursor + 16 <= vnEnd; a++) {
      const vnaNameOff = buf.readUInt32LE(auxCursor + 8);
      const vnaNext = buf.readUInt32LE(auxCursor + 12);
      const verName = vnaNameOff < strSize
        ? readCString(buf, strOff + vnaNameOff, strEnd)
        : '';
      if (verName) {
        versions.push(verName);
        if (verName === 'GLIBC_PRIVATE') {
          glibcViolations.push({
            file: fileName || label,
            version: verName,
            reason: 'forbidden private GLIBC symbol dependency',
          });
        } else {
          const gm = GLIBC_VERSION_RE.exec(verName);
          if (gm) {
            glibcVersionSet.add(verName);
            if (compareGlibcVersions(gm[1], maxGlibc) > 0) {
              glibcViolations.push({
                file: fileName || label,
                version: verName,
                reason: `exceeds R13 Debian 12 GLIBC baseline (<= GLIBC_${maxGlibc})`,
              });
            }
          }
        }
      }
      if (vnaNext === 0) break;
      const nextAux = auxCursor + vnaNext;
      if (nextAux <= auxCursor) break;
      auxCursor = nextAux;
    }
    verneed.push({ file: fileName, versions });
    if (vnNext === 0) break;
    const nextCursor = cursor + vnNext;
    if (nextCursor <= cursor) break;
    cursor = nextCursor;
  }
}

/**
 * Parse raw ELF64 bytes directly in Node.js (zero external tool dependencies) and validate
 * ELF64 structure, `PT_LOAD` bounds, `PT_DYNAMIC` (works even when section headers are stripped),
 * `DT_NEEDED` dependency closure, and `.gnu.version_r` (`VERNEED`) GLIBC version bounds
 * (`<= maxGlibc`, default `'2.36'` Debian 12 baseline).
 * @param {Buffer | Uint8Array} rawBytes
 * @param {string} label
 * @param {{ maxGlibc?: string }} [opts]
 */
export function inspectElf64Bytes(rawBytes, label = '<memory>', opts = {}) {
  const buf = Buffer.isBuffer(rawBytes) ? rawBytes : Buffer.from(rawBytes);
  const maxGlibc = opts.maxGlibc ?? R13_LINUX_GLIBC_BASELINE;
  if (buf.length < 64) {
    throw new TypeError(`r13-elf-audit (${label}): file smaller than 64 bytes`);
  }
  const isElf = buf[0] === 0x7f && buf[1] === 0x45 && buf[2] === 0x4c && buf[3] === 0x46;
  const eiClass = buf[4]; // 2 = ELFCLASS64
  const eiData = buf[5]; // 1 = ELFDATA2LSB
  const isElf64 = isElf && eiClass === 2 && eiData === 1;
  const eType = isElf64 ? buf.readUInt16LE(16) : 0; // 1=ET_REL, 2=ET_EXEC, 3=ET_DYN
  const eMachine = isElf64 ? buf.readUInt16LE(18) : 0; // 62=EM_X86_64, 183=EM_AARCH64
  const ePhoff = isElf64 ? Number(buf.readBigUInt64LE(32)) : 0;
  const eShoff = isElf64 ? Number(buf.readBigUInt64LE(40)) : 0;
  const ePhentsize = isElf64 ? buf.readUInt16LE(54) : 0;
  const ePhnum = isElf64 ? buf.readUInt16LE(56) : 0;
  const eShentsize = isElf64 ? buf.readUInt16LE(58) : 0;
  const eShnum = isElf64 ? buf.readUInt16LE(60) : 0;

  let phdrTableTruncated = false;
  let shdrTableTruncated = false;
  let hasPtDynamic = false;
  let dynamicTableMalformed = false;
  let ptLoadBoundsOk = true;
  /** @type {Array<{ offset: number, vaddr: number, filesz: number, align: number }>} */
  const ptLoads = [];
  let ptDynOff = 0;
  let ptDynFilesz = 0;

  if (isElf64 && ePhnum > 0) {
    if (ePhoff === 0 || ePhentsize < 56 || ePhnum > 4096 || ePhoff + ePhnum * ePhentsize > buf.length) {
      phdrTableTruncated = true;
    } else {
      for (let i = 0; i < ePhnum; i++) {
        const off = ePhoff + i * ePhentsize;
        const pType = buf.readUInt32LE(off);
        if (pType === PT_LOAD) {
          const pOffset = Number(buf.readBigUInt64LE(off + 8));
          const pVaddr = Number(buf.readBigUInt64LE(off + 16));
          const pFilesz = Number(buf.readBigUInt64LE(off + 32));
          const pAlign = Number(buf.readBigUInt64LE(off + 48));
          if (pOffset + pFilesz > buf.length) ptLoadBoundsOk = false;
          ptLoads.push({ offset: pOffset, vaddr: pVaddr, filesz: pFilesz, align: pAlign });
        } else if (pType === PT_DYNAMIC) {
          hasPtDynamic = true;
          ptDynOff = Number(buf.readBigUInt64LE(off + 8));
          ptDynFilesz = Number(buf.readBigUInt64LE(off + 32));
          if (ptDynOff + ptDynFilesz > buf.length) dynamicTableMalformed = true;
        }
      }
    }
  }

  /** @type {Array<{ type: number, offset: number, size: number, link: number, info: number }>} */
  const sections = [];
  if (isElf64 && eShnum > 0) {
    if (eShoff === 0 || eShentsize < 64 || eShnum > 4096 || eShoff + eShnum * eShentsize > buf.length) {
      shdrTableTruncated = true;
    } else {
      for (let i = 0; i < eShnum; i++) {
        const off = eShoff + i * eShentsize;
        sections.push({
          type: buf.readUInt32LE(off + 4),
          offset: Number(buf.readBigUInt64LE(off + 24)),
          size: Number(buf.readBigUInt64LE(off + 32)),
          link: buf.readUInt32LE(off + 40),
          info: buf.readUInt32LE(off + 44),
        });
      }
    }
  }

  /** @type {string[]} */
  const needed = [];
  /** @type {Array<{ file: string, versions: string[] }>} */
  const verneed = [];
  /** @type {Set<string>} */
  const glibcVersionSet = new Set();
  /** @type {Array<{ file: string, version: string, reason: string }>} */
  const glibcViolations = [];

  // 1. Parse PT_DYNAMIC directly (handles section-header-stripped ELF64 binaries!)
  if (isElf64 && hasPtDynamic && !dynamicTableMalformed) {
    /** @type {number[]} */
    const dynNeededOffs = [];
    /** @type {number | null} */
    let strtabVaddr = null;
    /** @type {number | null} */
    let strsz = null;
    /** @type {number | null} */
    let verneedVaddr = null;
    let verneedNum = 0;

    const dynEnd = Math.min(buf.length, ptDynOff + ptDynFilesz);
    for (let p = ptDynOff; p + 16 <= dynEnd; p += 16) {
      const dTag = buf.readBigInt64LE(p);
      const dVal = Number(buf.readBigUInt64LE(p + 8));
      if (dTag === DT_NULL) break;
      if (dTag === DT_NEEDED) dynNeededOffs.push(dVal);
      else if (dTag === DT_STRTAB) strtabVaddr = dVal;
      else if (dTag === DT_STRSZ) strsz = dVal;
      else if (dTag === DT_VERNEED) verneedVaddr = dVal;
      else if (dTag === DT_VERNEEDNUM) verneedNum = dVal;
    }

    if (dynNeededOffs.length > 0 || verneedVaddr !== null) {
      const strMap = strtabVaddr !== null ? mapElfVaddrToFile(ptLoads, strtabVaddr, buf.length) : null;
      if (!strMap) {
        dynamicTableMalformed = true;
      } else {
        const strEnd = strsz !== null ? Math.min(buf.length, strMap.off + strsz) : strMap.segEnd;
        const strSize = Math.max(0, strEnd - strMap.off);
        for (const noff of dynNeededOffs) {
          if (noff < 0 || noff >= strSize) {
            dynamicTableMalformed = true;
            continue;
          }
          const libName = readCString(buf, strMap.off + noff, strEnd);
          if (libName) needed.push(libName);
        }
        if (verneedVaddr !== null) {
          const vnMap = mapElfVaddrToFile(ptLoads, verneedVaddr, buf.length);
          if (!vnMap) {
            dynamicTableMalformed = true;
          } else {
            const maxEntries = verneedNum > 0 ? Math.min(verneedNum, 4096) : 4096;
            parseVerneedBuffer(
              buf,
              vnMap.off,
              vnMap.segEnd,
              maxEntries,
              strMap.off,
              strEnd,
              label,
              maxGlibc,
              verneed,
              glibcVersionSet,
              glibcViolations,
            );
          }
        }
      }
    }
  }

  // 2. Also inspect section headers (SHT_DYNAMIC / SHT_GNU_VERNEED) when present
  for (const sec of sections) {
    if (sec.type === SHT_DYNAMIC && sec.link < sections.length) {
      const strSec = sections[sec.link];
      const strEnd = Math.min(buf.length, strSec.offset + strSec.size);
      const dynEnd = Math.min(buf.length, sec.offset + sec.size);
      for (let p = sec.offset; p + 16 <= dynEnd; p += 16) {
        const dTag = buf.readBigInt64LE(p);
        const dVal = Number(buf.readBigUInt64LE(p + 8));
        if (dTag === DT_NULL) break;
        if (dTag === DT_NEEDED && dVal < strSec.size) {
          const libName = readCString(buf, strSec.offset + dVal, strEnd);
          if (libName) needed.push(libName);
        }
      }
    } else if (sec.type === SHT_GNU_VERNEED && sec.link < sections.length) {
      const strSec = sections[sec.link];
      const strEnd = Math.min(buf.length, strSec.offset + strSec.size);
      const vnEnd = Math.min(buf.length, sec.offset + sec.size);
      const maxEntries = sec.info > 0 ? Math.min(sec.info, 4096) : 4096;
      parseVerneedBuffer(
        buf,
        sec.offset,
        vnEnd,
        maxEntries,
        strSec.offset,
        strEnd,
        label,
        maxGlibc,
        verneed,
        glibcVersionSet,
        glibcViolations,
      );
    }
  }

  const uniqueNeeded = [...new Set(needed)];
  const dedupedGlibcViolations = [];
  const seenGv = new Set();
  for (const gv of glibcViolations) {
    const k = `${gv.file}\0${gv.version}`;
    if (!seenGv.has(k)) {
      seenGv.add(k);
      dedupedGlibcViolations.push(gv);
    }
  }
  const allReferencedLibs = [...new Set([...uniqueNeeded, ...verneed.map((v) => v.file).filter(Boolean)])];
  const forbidden = allReferencedLibs.filter((lib) => findForbiddenTokens(lib).length > 0);
  const glibcVersions = [...glibcVersionSet].sort(compareGlibcVersions);
  const maxGlibcVersion = glibcVersions.length > 0 ? glibcVersions[glibcVersions.length - 1] : null;
  const isX86_64 = eMachine === 62;

  return {
    path: path.basename(label),
    bytes: buf.length,
    sha256: `sha256:${createHash('sha256').update(buf).digest('hex')}`,
    isElf64,
    eType,
    eMachine,
    isX86_64,
    phdrTableTruncated,
    shdrTableTruncated,
    hasPtDynamic,
    dynamicTableMalformed,
    ptLoadBoundsOk,
    needed: uniqueNeeded,
    forbidden,
    verneed,
    glibcVersions,
    maxGlibcVersion,
    maxGlibcBaseline: `GLIBC_${maxGlibc}`,
    glibcViolations: dedupedGlibcViolations,
    ok:
      isElf64 &&
      isX86_64 &&
      !phdrTableTruncated &&
      !shdrTableTruncated &&
      !dynamicTableMalformed &&
      ptLoadBoundsOk &&
      forbidden.length === 0 &&
      dedupedGlibcViolations.length === 0,
  };
}

/**
 * Inspect an ELF64 binary file on disk for x86-64 validity, zero forbidden `DT_NEEDED`
 * shared libraries, and `GLIBC_*` versioned symbol ceiling compliance (`<= GLIBC_2.36`).
 * @param {string} filePath
 * @param {{ maxGlibc?: string }} [opts]
 */
export async function inspectElf64Binary(filePath, opts = {}) {
  const buf = await readFile(filePath);
  return inspectElf64Bytes(buf, filePath, opts);
}

/**
 * Inspect a Unix static archive (`.a`) header (`!<arch>\n`) and verify embedded ELF64 members.
 * @param {string} filePath
 */
export async function inspectUnixStaticArchive(filePath) {
  const buf = await readFile(filePath);
  const isArchive = buf.length >= 8 && buf.subarray(0, 8).toString('ascii') === '!<arch>\n';
  const containsElf = buf.indexOf(Buffer.from([0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01])) !== -1;
  return {
    path: path.basename(filePath),
    bytes: buf.length,
    sha256: `sha256:${createHash('sha256').update(buf).digest('hex')}`,
    isArchive,
    containsElf64Member: containsElf,
    ok: isArchive && containsElf,
  };
}

/**
 * Audit a batch of shipping Linux x64 ELF64 binaries (`tsfg-runtime`, `tsfg-vm`, `libtsfg_runtime.so`, etc.)
 * for zero forbidden dynamic dependencies and R13 Debian 12 GLIBC baseline (`<= GLIBC_2.36`).
 * @param {string[]} binaryPaths
 * @param {{ maxGlibc?: string }} [opts]
 */
export async function auditElf64DependencyAndGlibcBaseline(binaryPaths, opts = {}) {
  const maxGlibc = opts.maxGlibc ?? R13_LINUX_GLIBC_BASELINE;
  const binaries = [];
  /** @type {Array<{ file: string, kind: string, detail: string }>} */
  const violations = [];

  for (const binPath of binaryPaths) {
    const info = await inspectElf64Binary(binPath, { maxGlibc });
    binaries.push({ ...info, fullPath: binPath });
    if (!info.isElf64 || !info.isX86_64) {
      violations.push({
        file: binPath,
        kind: 'invalid_elf64_arch',
        detail: `isElf64=${info.isElf64} eMachine=${info.eMachine}`,
      });
    }
    if (info.phdrTableTruncated) {
      violations.push({
        file: binPath,
        kind: 'truncated_phdr_table',
        detail: 'ELF64 program header table truncated or malformed',
      });
    }
    if (info.shdrTableTruncated) {
      violations.push({
        file: binPath,
        kind: 'truncated_shdr_table',
        detail: 'ELF64 section header table truncated or malformed',
      });
    }
    if (info.dynamicTableMalformed) {
      violations.push({
        file: binPath,
        kind: 'malformed_pt_dynamic',
        detail: 'ELF64 PT_DYNAMIC metadata malformed or unmappable',
      });
    }
    if (!info.ptLoadBoundsOk) {
      violations.push({
        file: binPath,
        kind: 'pt_load_out_of_bounds',
        detail: 'ELF64 PT_LOAD segment extends beyond file bounds',
      });
    }
    for (const lib of info.forbidden) {
      violations.push({
        file: binPath,
        kind: 'forbidden_dt_needed',
        detail: `${lib} (${findForbiddenTokens(lib).join(',')})`,
      });
    }
    for (const gv of info.glibcViolations) {
      violations.push({
        file: binPath,
        kind: 'glibc_baseline_exceeded',
        detail: `${gv.file}: ${gv.version} (${gv.reason})`,
      });
    }
  }

  return {
    ok: violations.length === 0 && binaries.length > 0,
    maxGlibcBaseline: `GLIBC_${maxGlibc}`,
    binaries,
    violations,
  };
}

function classifyInstructionEncoding(rawHex, asmText) {
  const cleanedAsm = asmText.replace(/\s+#.*$/, '').trim();
  const tokens = cleanedAsm.split(/\s+/);
  const mnemonic = (tokens[0] ?? '').toLowerCase();
  const operands = tokens.slice(1).join(' ');

  const rawBytes = rawHex
    .trim()
    .toLowerCase()
    .split(/\s+/)
    .filter((b) => /^[0-9a-f]{2}$/.test(b));

  let idx = 0;
  while (idx < rawBytes.length && SEGMENT_PREFIX_BYTES.has(rawBytes[idx])) idx++;
  const leadByte = rawBytes[idx] ?? '';

  const usesYmm = /\b%?ymm\d+\b/i.test(operands);
  const usesZmm = /\b%?(?:zmm\d+|k[0-7])\b/i.test(operands);
  const hasEvex = leadByte === '62' || usesZmm;
  const hasVex = leadByte === 'c4' || leadByte === 'c5' || usesYmm;
  const isAvx = hasVex || hasEvex || (/^v[a-z]/.test(mnemonic) && !NON_AVX_V_MNEMONICS.has(mnemonic));
  const isFma = FMA_MNEMONIC_RE.test(mnemonic);

  return {
    rawBytes,
    mnemonic,
    operands,
    hasVex,
    hasEvex,
    usesYmm,
    usesZmm,
    isAvx,
    isFma,
  };
}

/**
 * Parse `llvm-objdump -d` stdout into per-symbol instruction records with raw byte prefix
 * (`VEX` `0xC4`/`0xC5`, `EVEX` `0x62`) and mnemonic/register (`ymm`/`zmm`/`vfmadd*`) classification.
 * @param {string} disasmText
 */
export function parseDisassemblyText(disasmText) {
  const lines = disasmText.split(/\r?\n/);
  /** @type {Map<string, { name: string, instructions: Array<any> }>} */
  const symbols = new Map();
  let currentSymbol = '<unknown>';
  let totalInstructions = 0;

  for (const line of lines) {
    const symMatch = /^[0-9a-fA-F]+\s+<([^>]+)>:\s*$/.exec(line);
    if (symMatch) {
      currentSymbol = symMatch[1];
      if (!symbols.has(currentSymbol)) {
        symbols.set(currentSymbol, { name: currentSymbol, instructions: [] });
      }
      continue;
    }
    const parts = line.split('\t');
    if (parts.length < 3) continue;
    const addrMatch = /^\s*([0-9a-fA-F]+):/.exec(parts[0]);
    if (!addrMatch) continue;
    const rawHex = parts[1].trim();
    const asmText = parts.slice(2).join(' ').trim();
    if (!asmText) continue;

    const info = classifyInstructionEncoding(rawHex, asmText);
    if (!symbols.has(currentSymbol)) {
      symbols.set(currentSymbol, { name: currentSymbol, instructions: [] });
    }
    symbols.get(currentSymbol).instructions.push({
      address: addrMatch[1],
      symbol: currentSymbol,
      asm: asmText,
      ...info,
    });
    totalInstructions++;
  }

  return { symbols, totalInstructions };
}

function runLlvmObjdumpDisasm(binaryPath, opts = {}) {
  if (!existsSync(binaryPath)) {
    throw new Error(`r13-isa-audit: target binary not found: ${binaryPath}`);
  }
  const objdump = resolveLlvmObjdumpExe(opts.objdumpExe);
  if (!objdump || (path.isAbsolute(objdump) && !existsSync(objdump))) {
    throw new Error('r13-isa-audit: llvm-objdump executable not found in locked toolchain closure');
  }
  const args = ['-d'];
  if (Array.isArray(opts.symbols) && opts.symbols.length > 0) {
    args.push(`--disassemble-symbols=${opts.symbols.join(',')}`);
  }
  args.push(binaryPath);

  const res = spawnSync(objdump, args, {
    encoding: 'utf8',
    windowsHide: true,
    maxBuffer: 256 * 1024 * 1024,
  });
  if (res.error) {
    throw new Error(`r13-isa-audit: failed to spawn llvm-objdump (${objdump}): ${res.error.message}`);
  }
  if (res.status !== 0) {
    throw new Error(`r13-isa-audit: llvm-objdump failed (exit ${res.status}) on ${binaryPath}:\n${res.stderr}`);
  }
  return { objdump, stdout: res.stdout };
}

/**
 * Audit parsed disassembly for strict `x86-64-v2` baseline compliance:
 * ZERO VEX (`0xC4`/`0xC5`), ZERO EVEX (`0x62`), ZERO AVX/AVX2/AVX-512/YMM/ZMM/FMA instructions.
 * @param {string} disasmText
 * @param {{ label?: string, requiredSymbols?: string[], maxViolations?: number }} [opts]
 */
export function auditDisassemblyForBaselineV2(disasmText, opts = {}) {
  const parsed = parseDisassemblyText(disasmText);
  const requiredSymbols = opts.requiredSymbols ?? [];
  const maxViolations = opts.maxViolations ?? 25;
  const missingSymbols = requiredSymbols.filter((s) => !parsed.symbols.has(s));

  let instructionCount = 0;
  let vexCount = 0;
  let evexCount = 0;
  let avxCount = 0;
  let fmaCount = 0;
  /** @type {Array<{ symbol: string, address: string, asm: string, reasons: string[] }>} */
  const violations = [];

  const targetList = requiredSymbols.length > 0
    ? requiredSymbols.map((s) => parsed.symbols.get(s)).filter(Boolean)
    : [...parsed.symbols.values()];

  for (const sym of targetList) {
    for (const insn of sym.instructions) {
      instructionCount++;
      const reasons = [];
      if (insn.hasVex) { vexCount++; reasons.push('vex'); }
      if (insn.hasEvex) { evexCount++; reasons.push('evex'); }
      if (insn.isAvx) { avxCount++; reasons.push('avx'); }
      if (insn.isFma) { fmaCount++; reasons.push('fma'); }
      if (reasons.length > 0 && violations.length < maxViolations) {
        violations.push({
          symbol: insn.symbol,
          address: insn.address,
          asm: insn.asm,
          reasons,
        });
      }
    }
  }

  return {
    ok: missingSymbols.length === 0 && instructionCount > 0 && vexCount === 0 && evexCount === 0 && avxCount === 0 && fmaCount === 0,
    label: opts.label ?? '<disasm>',
    isa: 'x86-64-v2',
    checkedSymbols: targetList.map((s) => s.name),
    missingSymbols,
    instructionCount,
    vexCount,
    evexCount,
    avxCount,
    fmaCount,
    violations,
  };
}

/**
 * Audit parsed disassembly for dual-ISA `_avx2` strict IEEE-754 compliance:
 * requires genuine AVX2 YMM (`v*` with `ymm*`) instructions AND asserts ZERO EVEX/AVX-512
 * (`0x62` / `zmm*`) and ZERO implicit FMA (`vfmadd*`/`vfmsub*`/`vfnmadd*`/`vfnmsub*`) instructions.
 * @param {string} disasmText
 * @param {string[]} requiredSymbols
 * @param {{ label?: string, requireYmm?: boolean, maxViolations?: number }} [opts]
 */
export function auditDisassemblyForAvx2NoFma(disasmText, requiredSymbols, opts = {}) {
  const parsed = parseDisassemblyText(disasmText);
  const requireYmm = opts.requireYmm !== false;
  const maxViolations = opts.maxViolations ?? 25;
  const missingSymbols = requiredSymbols.filter((s) => !parsed.symbols.has(s));

  let instructionCount = 0;
  let avx2YmmCount = 0;
  let evexCount = 0;
  let fmaCount = 0;
  /** @type {Array<{ symbol: string, address: string, asm: string, reasons: string[] }>} */
  const violations = [];
  /** @type {Record<string, { instructions: number, avx2YmmCount: number, evexCount: number, fmaCount: number }>} */
  const perSymbol = {};

  for (const symName of requiredSymbols) {
    const sym = parsed.symbols.get(symName);
    if (!sym) continue;
    let symYmm = 0;
    let symEvex = 0;
    let symFma = 0;
    for (const insn of sym.instructions) {
      instructionCount++;
      if (insn.isAvx && insn.usesYmm) {
        avx2YmmCount++;
        symYmm++;
      }
      const reasons = [];
      if (insn.hasEvex) { evexCount++; symEvex++; reasons.push('evex_avx512'); }
      if (insn.isFma) { fmaCount++; symFma++; reasons.push('implicit_fma'); }
      if (reasons.length > 0 && violations.length < maxViolations) {
        violations.push({
          symbol: insn.symbol,
          address: insn.address,
          asm: insn.asm,
          reasons,
        });
      }
    }
    perSymbol[symName] = {
      instructions: sym.instructions.length,
      avx2YmmCount: symYmm,
      evexCount: symEvex,
      fmaCount: symFma,
    };
    if (requireYmm && symYmm === 0 && violations.length < maxViolations) {
      violations.push({
        symbol: symName,
        address: '0',
        asm: '<symbol>',
        reasons: ['missing_avx2_ymm_instructions'],
      });
    }
  }

  return {
    ok:
      missingSymbols.length === 0 &&
      instructionCount > 0 &&
      evexCount === 0 &&
      fmaCount === 0 &&
      (!requireYmm || Object.values(perSymbol).every((s) => s.avx2YmmCount > 0)),
    label: opts.label ?? '<disasm>',
    isa: 'avx2-no-fma',
    checkedSymbols: requiredSymbols.filter((s) => parsed.symbols.has(s)),
    missingSymbols,
    instructionCount,
    avx2YmmCount,
    evexCount,
    fmaCount,
    perSymbol,
    violations,
  };
}

/**
 * Disassemble a native x86-64 binary/object with locked `llvm-objdump` and assert strict
 * `x86-64-v2` baseline compliance (zero VEX/EVEX/AVX/AVX2/AVX-512/FMA instructions).
 * @param {string} binaryPath
 * @param {{ symbols?: string[], objdumpExe?: string }} [opts]
 */
export function auditBaselineV2Binary(binaryPath, opts = {}) {
  const { stdout } = runLlvmObjdumpDisasm(binaryPath, opts);
  const report = auditDisassemblyForBaselineV2(stdout, {
    label: path.basename(binaryPath),
    requiredSymbols: opts.symbols ?? [],
  });
  return {
    ...report,
    binary: path.basename(binaryPath),
    path: binaryPath,
  };
}

/**
 * Disassemble dual-ISA `_avx2` AOT symbols with locked `llvm-objdump` and assert genuine
 * AVX2 YMM instructions are emitted with ZERO EVEX/AVX-512 and ZERO implicit FMA instructions.
 * @param {string} binaryPath
 * @param {string[]} symbols
 * @param {{ objdumpExe?: string, requireYmm?: boolean }} [opts]
 */
export function auditAvx2NoFmaSymbols(binaryPath, symbols, opts = {}) {
  const { stdout } = runLlvmObjdumpDisasm(binaryPath, { ...opts, symbols });
  const report = auditDisassemblyForAvx2NoFma(stdout, symbols, {
    label: path.basename(binaryPath),
    requireYmm: opts.requireYmm,
  });
  return {
    ...report,
    binary: path.basename(binaryPath),
    path: binaryPath,
  };
}

/**
 * Audit a compiled dual-ISA AOT object/library containing `<sym>_v2` and `<sym>_avx2` entry points.
 * If `symbolPairs` is omitted, automatically discovers all matching `*_v2` / `*_avx2` symbol pairs.
 * @param {string} objectPath
 * @param {Array<{ v2: string, avx2: string }> | null} [symbolPairs]
 * @param {{ objdumpExe?: string, requireYmm?: boolean }} [opts]
 */
export function auditDualIsaAotObject(objectPath, symbolPairs = null, opts = {}) {
  let pairs = symbolPairs;
  if (!Array.isArray(pairs) || pairs.length === 0) {
    const { stdout } = runLlvmObjdumpDisasm(objectPath, { objdumpExe: opts.objdumpExe });
    const parsed = parseDisassemblyText(stdout);
    const names = [...parsed.symbols.keys()];
    pairs = [];
    for (const name of names) {
      if (name.endsWith('_v2')) {
        const avx2Name = `${name.slice(0, -3)}_avx2`;
        if (parsed.symbols.has(avx2Name)) {
          pairs.push({ v2: name, avx2: avx2Name });
        }
      }
    }
    const v2Symbols = pairs.map((p) => p.v2);
    const avx2Symbols = pairs.map((p) => p.avx2);
    const baselineV2 = auditDisassemblyForBaselineV2(stdout, {
      label: path.basename(objectPath),
      requiredSymbols: v2Symbols,
    });
    const avx2NoFma = auditDisassemblyForAvx2NoFma(stdout, avx2Symbols, {
      label: path.basename(objectPath),
      requireYmm: opts.requireYmm,
    });
    return {
      ok: pairs.length > 0 && baselineV2.ok && avx2NoFma.ok,
      objectPath,
      symbolPairs: pairs,
      baselineV2,
      avx2NoFma,
      violations: [...baselineV2.violations, ...avx2NoFma.violations],
    };
  }

  const v2Symbols = pairs.map((p) => p.v2);
  const avx2Symbols = pairs.map((p) => p.avx2);
  const baselineV2 = auditBaselineV2Binary(objectPath, { ...opts, symbols: v2Symbols });
  const avx2NoFma = auditAvx2NoFmaSymbols(objectPath, avx2Symbols, opts);
  return {
    ok: baselineV2.ok && avx2NoFma.ok,
    objectPath,
    symbolPairs: pairs,
    baselineV2,
    avx2NoFma,
    violations: [...baselineV2.violations, ...avx2NoFma.violations],
  };
}

/**
 * Audit a list of shipping baseline `x86-64-v2` runtime binaries (Windows PE32+ and/or Linux ELF64)
 * for zero VEX/EVEX/AVX/AVX2/AVX-512/FMA leakage.
 * @param {string[]} binaryPaths
 * @param {{ objdumpExe?: string }} [opts]
 */
export function auditShippingRuntimeIsaBaseline(binaryPaths, opts = {}) {
  const results = [];
  const violations = [];
  for (const binPath of binaryPaths) {
    const res = auditBaselineV2Binary(binPath, opts);
    results.push({
      binary: res.binary,
      isa: res.isa,
      instructionCount: res.instructionCount,
      vexCount: res.vexCount,
      evexCount: res.evexCount,
      avxCount: res.avxCount,
      fmaCount: res.fmaCount,
      ok: res.ok,
    });
    if (!res.ok) {
      violations.push({
        binary: res.binary,
        path: binPath,
        vexCount: res.vexCount,
        evexCount: res.evexCount,
        avxCount: res.avxCount,
        fmaCount: res.fmaCount,
        sample: res.violations.slice(0, 5),
      });
    }
  }
  return {
    ok: results.length > 0 && violations.length === 0,
    isaBaseline: 'x86-64-v2',
    binaries: results,
    violations,
  };
}

/**
 * Audit AArch64 `llvm-objdump -d` disassembly for strict ARMv8.0-A + NEON determinism:
 * ZERO AArch64 FMA (`fmadd`/`fmsub`/`fnmadd`/`fnmsub`/`fmla`/`fmls`/`fmlal`/`fmlsl`/`fcmla`)
 * and ZERO SVE/SVE2 instructions (`z0..z31.<lane>`, `p0..p15`, `whilel*`, `ptrue`, etc.).
 * @param {string} disasmText
 * @param {{ label?: string, maxViolations?: number }} [opts]
 */
export function auditDisassemblyForAArch64NoFmaNoSve(disasmText, opts = {}) {
  const lines = disasmText.split(/\r?\n/);
  const maxViolations = opts.maxViolations ?? 25;
  let currentSymbol = '<unknown>';
  let instructionCount = 0;
  let fmaCount = 0;
  let sveCount = 0;
  /** @type {Array<{ symbol: string, address: string, asm: string, reasons: string[] }>} */
  const violations = [];

  for (const line of lines) {
    const symMatch = /^[0-9a-fA-F]+\s+<([^>]+)>:\s*$/.exec(line);
    if (symMatch) {
      currentSymbol = symMatch[1];
      continue;
    }
    const insnMatch = /^\s*([0-9a-fA-F]+):\s+(?:[0-9a-fA-F]{8}|(?:[0-9a-fA-F]{2}\s+){4})\s+(.+)$/.exec(line);
    if (!insnMatch) continue;
    const address = insnMatch[1];
    const asmText = insnMatch[2].replace(/\s*(?:\/\/|#).*$/, '').trim();
    if (!asmText) continue;
    const tokens = asmText.split(/\s+/);
    const mnemonic = (tokens[0] ?? '').toLowerCase();
    const operands = tokens.slice(1).join(' ').replace(/<[^>]*>/g, '');
    if (!mnemonic || mnemonic.startsWith('.')) continue;

    instructionCount++;
    const reasons = [];
    if (AARCH64_FMA_MNEMONIC_RE.test(mnemonic)) {
      fmaCount++;
      reasons.push('aarch64_fma');
    }
    if (AARCH64_SVE_MNEMONIC_RE.test(mnemonic) || AARCH64_SVE_REG_RE.test(operands)) {
      sveCount++;
      reasons.push('aarch64_sve');
    }
    if (reasons.length > 0 && violations.length < maxViolations) {
      violations.push({ symbol: currentSymbol, address, asm: asmText, reasons });
    }
  }

  return {
    ok: instructionCount > 0 && fmaCount === 0 && sveCount === 0,
    label: opts.label ?? '<disasm>',
    isa: 'armv8.0-a-neon-no-fma-no-sve',
    instructionCount,
    fmaCount,
    sveCount,
    violations,
  };
}

/**
 * Disassemble a native AArch64 binary/object with locked `llvm-objdump` and assert
 * zero FMA and zero SVE/SVE2 instructions.
 * @param {string} binaryPath
 * @param {{ objdumpExe?: string }} [opts]
 */
export function auditAArch64NoFmaNoSveBinary(binaryPath, opts = {}) {
  const { stdout } = runLlvmObjdumpDisasm(binaryPath, opts);
  const report = auditDisassemblyForAArch64NoFmaNoSve(stdout, { label: path.basename(binaryPath) });
  return {
    ...report,
    binary: path.basename(binaryPath),
    path: binaryPath,
  };
}

/**
 * Audit a batch of shipping Linux ARM64 runtime binaries (`tsfg-runtime`, `tsfg-vm`, `libtsfg_runtime.so`)
 * for strict ARMv8.0-A + NEON compliance (zero AArch64 FMA and zero SVE/SVE2 instructions).
 * @param {string[]} binaryPaths
 * @param {{ objdumpExe?: string }} [opts]
 */
export function auditShippingRuntimeAArch64IsaBaseline(binaryPaths, opts = {}) {
  const results = [];
  const violations = [];
  for (const binPath of binaryPaths) {
    const res = auditAArch64NoFmaNoSveBinary(binPath, opts);
    results.push({
      binary: res.binary,
      isa: res.isa,
      instructionCount: res.instructionCount,
      fmaCount: res.fmaCount,
      sveCount: res.sveCount,
      ok: res.ok,
    });
    if (!res.ok) {
      violations.push({
        binary: res.binary,
        path: binPath,
        fmaCount: res.fmaCount,
        sveCount: res.sveCount,
        sample: res.violations.slice(0, 5),
      });
    }
  }
  return {
    ok: results.length > 0 && violations.length === 0,
    isaBaseline: 'armv8.0-a-neon-no-fma-no-sve',
    binaries: results,
    violations,
  };
}
