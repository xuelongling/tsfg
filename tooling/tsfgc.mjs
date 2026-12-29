// SPDX-License-Identifier: MIT
// Official `tsfgc` CLI Entrypoint.
import { parseTsfgcArgs } from './cli/args.mjs';
import { runTsfgcCommand } from './cli/commands.mjs';

try {
  const parsed = parseTsfgcArgs(process.argv.slice(2));
  const exitCode = await runTsfgcCommand(parsed);
  process.exit(exitCode);
} catch (error) {
  if (error instanceof Error && 'status' in error && error.status === 'reject' && 'code' in error) {
    process.stdout.write(JSON.stringify({ status: 'reject', code: error.code, message: error.message }) + '\n');
  }
  process.stderr.write(`${error.message}\n`);
  process.exitCode = 2;
}
