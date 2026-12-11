// SPDX-License-Identifier: MIT
// Embedded Official tsfg Core Prelude & Windows x64 Frontend Configuration.
// Mirrors `compiler/stdlib/tsfg-prelude.d.ts` directly so standalone SDK
// distributions stay in exact parity with `tsfg-frontend --tsfg-prelude-v1`.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { WINDOWS_X64_TARGET } from '../tsfg-identity.mjs';

export const TSFG_PRELUDE_VIRTUAL_PATH = '/src/tsfg-prelude.d.ts';

export const TSFG_PRELUDE_DTS = readFileSync(new URL('./tsfg-prelude.d.ts', import.meta.url), 'utf8');

export const TSFG_PRELUDE_SHA256 = createHash('sha256')
  .update(Buffer.from(TSFG_PRELUDE_DTS, 'utf8'))
  .digest('hex');

export const TSFG_FRONTEND_DECLARATIONS = Object.freeze({
  paths: [TSFG_PRELUDE_VIRTUAL_PATH],
  version: 'tsfg-prelude-v1',
});

export const TSFG_FRONTEND_CONFIG = Object.freeze({
  allowJs: false,
  noEmit: true,
  strict: true,
});

export const TSFG_FRONTEND_TARGET = Object.freeze({
  llvmDataLayout: WINDOWS_X64_TARGET.llvmDataLayout,
  pointerBits: '64',
  target: WINDOWS_X64_TARGET.target,
  triple: WINDOWS_X64_TARGET.triple,
});
