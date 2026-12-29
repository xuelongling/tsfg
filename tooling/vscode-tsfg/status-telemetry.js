// SPDX-License-Identifier: MIT
// VS Code Status Bar Telemetry & Live `tsfgc service --watch --timings` Session Controller.
'use strict';

const { spawn } = require('node:child_process');
const { EventEmitter } = require('node:events');
const path = require('node:path');
const { resolveTsfgcSpawn } = require('./lsp-client.js');

function formatTierLabel(tier) {
  switch (String(tier || 'bytecode')) {
    case 'native': return 'AOT';
    case 'three_phase': return 'VM/AOT';
    case 'bytecode':
    default:
      return 'VM';
  }
}

function formatMs(val) {
  const n = Number(val ?? 0);
  if (!Number.isFinite(n)) return '0';
  return n >= 10 ? String(Math.round(n)) : String(Math.round(n * 100) / 100);
}

function formatStageBreakdown(timingsMs) {
  if (!timingsMs || typeof timingsMs !== 'object') {
    return 'No stage timings recorded yet.';
  }
  return [
    `5-Stage Patch Latency (total: ${formatMs(timingsMs.total)}ms):`,
    `  frontendSnapshot: ${formatMs(timingsMs.frontendSnapshot)}ms`,
    `  hirCoreIr:        ${formatMs(timingsMs.hirCoreIr)}ms`,
    `  bytecodeEmit:     ${formatMs(timingsMs.bytecodeEmit)}ms`,
    `  mlirLlvmCodegen:  ${formatMs(timingsMs.mlirLlvmCodegen)}ms`,
    `  lldLink:          ${formatMs(timingsMs.lldLink)}ms`,
  ].join('\n');
}

class TsfgStatusTelemetry extends EventEmitter {
  /**
   * @param {any} vscode
   * @param {{
   *   tsfgcPath?: string,
   *   defaultTier?: string,
   *   defaultFastLink?: boolean,
   *   outputChannel?: any,
   *   env?: NodeJS.ProcessEnv,
   * }} [options]
   */
  constructor(vscode, options = {}) {
    super();
    this.vscode = vscode;
    this.tsfgcPath = options.tsfgcPath || 'tsfgc';
    this.defaultTier = options.defaultTier || 'three_phase';
    this.defaultFastLink = options.defaultFastLink !== false;
    this.outputChannel = options.outputChannel || null;
    this.env = options.env || process.env;

    const alignment = vscode.StatusBarAlignment?.Left ?? 1;
    this.statusBarItem = vscode.window.createStatusBarItem(alignment, 100);
    this.statusBarItem.command = 'tsfg.startHotReload';

    this._child = null;
    this._stdoutBuf = '';
    this._stderrBuf = '';
    this._stopping = false;
    this._disposed = false;

    this.state = {
      status: 'idle',
      tier: this.defaultTier,
      watchFile: null,
      tweakFile: null,
      tmetaFile: null,
      patchCount: 0,
      lastPatchStatus: null,
      lastTimingsMs: null,
      lastTweak: null,
      lastError: null,
    };

    this._renderStatusBar();
    this.statusBarItem.show();
  }

  get isWatching() {
    return Boolean(this._child && this._child.exitCode === null && !this._child.killed);
  }

  getState() {
    return {
      ...this.state,
      text: this.statusBarItem.text,
      tooltip: this.statusBarItem.tooltip,
    };
  }

  _log(msg) {
    if (this.outputChannel && typeof this.outputChannel.appendLine === 'function') {
      this.outputChannel.appendLine(`[tsfg-service] ${msg}`);
    }
  }

  _renderStatusBar() {
    const tierLabel = formatTierLabel(this.state.tier);
    const totalMs = this.state.lastTimingsMs ? `${formatMs(this.state.lastTimingsMs.total)}ms` : null;

    if (this.state.status === 'watching') {
      const suffix = totalMs ? ` | Patch: ${totalMs}` : '';
      this.statusBarItem.text = `tsfg: Watching (${tierLabel})${suffix}`;
      this.statusBarItem.command = 'tsfg.stopHotReload';
    } else if (this.state.status === 'starting') {
      this.statusBarItem.text = `tsfg: Starting (${tierLabel})...`;
      this.statusBarItem.command = 'tsfg.stopHotReload';
    } else if (this.state.status === 'rejected') {
      this.statusBarItem.text = `tsfg: Patch Rejected (${tierLabel})`;
      this.statusBarItem.command = 'tsfg.stopHotReload';
    } else if (this.state.status === 'error') {
      this.statusBarItem.text = `tsfg: Service Error`;
      this.statusBarItem.command = 'tsfg.startHotReload';
    } else {
      this.statusBarItem.text = 'tsfg: Idle';
      this.statusBarItem.command = 'tsfg.startHotReload';
    }

    const lines = [
      `tsfg Hot-Reload Service (${this.state.status})`,
      `Tier: ${this.state.tier} (${tierLabel})`,
    ];
    if (this.state.watchFile) lines.push(`Watch: ${this.state.watchFile}`);
    if (this.state.tweakFile) lines.push(`Tweak: ${this.state.tweakFile}`);
    lines.push(`Patches Applied: ${this.state.patchCount}`);
    if (this.state.lastTimingsMs) {
      lines.push('');
      lines.push(formatStageBreakdown(this.state.lastTimingsMs));
    }
    if (this.state.lastTweak) {
      lines.push('');
      lines.push(`Last Tweak: ${JSON.stringify(this.state.lastTweak)}`);
    }
    if (this.state.lastError) {
      lines.push('');
      lines.push(`Last Error: ${this.state.lastError}`);
    }
    this.statusBarItem.tooltip = lines.join('\n');
  }

  /**
   * Process one newline-delimited JSON event line from `tsfgc service --watch --timings`.
   * @param {string} line
   */
  handleTelemetryLine(line) {
    const trimmed = String(line || '').trim();
    if (!trimmed) return null;
    let payload;
    try {
      payload = JSON.parse(trimmed);
    } catch {
      this._log(trimmed);
      return null;
    }

    if (payload.status === 'watching') {
      this.state.status = 'watching';
      this.state.tier = payload.tier || this.state.tier;
      this.state.watchFile = payload.file || this.state.watchFile;
      if (payload.tweakFile) this.state.tweakFile = payload.tweakFile;
      if (payload.tmetaFile) this.state.tmetaFile = payload.tmetaFile;
      if (payload.timingsMs) this.state.lastTimingsMs = payload.timingsMs;
      this.state.lastError = null;
      this._renderStatusBar();
      this.emit('watching', payload);
      return payload;
    }

    if (payload.event === 'hot-reload') {
      if (payload.timingsMs) this.state.lastTimingsMs = payload.timingsMs;
      this.state.lastPatchStatus = payload.status || 'patched';
      if (payload.status === 'rejected') {
        this.state.status = 'rejected';
        this.state.lastError = JSON.stringify(payload.rejected || []);
      } else {
        this.state.status = 'watching';
        this.state.patchCount += 1;
        this.state.lastError = null;
      }
      this._renderStatusBar();
      this.emit('hot-reload', payload);
      return payload;
    }

    if (payload.event === 'tmeta-tweak') {
      this.state.lastTweak = payload;
      this._renderStatusBar();
      this.emit('tmeta-tweak', payload);
      return payload;
    }

    if (payload.event === 'hot-reload-error' || payload.event === 'tmeta-tweak-error') {
      this.state.lastError = String(payload.message || 'unknown service error');
      this._renderStatusBar();
      this.emit('service-error', payload);
      return payload;
    }

    return payload;
  }

  /**
   * Launch `tsfgc service --watch <watchFile> --tier <tier> --timings` and stream live telemetry.
   * @param {string} watchFile
   * @param {{ tier?: string, fastLink?: boolean, tweakFile?: string, tmetaFile?: string, cwd?: string }} [opts]
   */
  async startWatch(watchFile, opts = {}) {
    if (this._disposed) throw new Error('TsfgStatusTelemetry has been disposed');
    await this.stopWatch();

    const tier = opts.tier || this.defaultTier;
    const fastLink = opts.fastLink !== undefined ? Boolean(opts.fastLink) : this.defaultFastLink;
    const absWatch = path.resolve(watchFile);
    const cliArgs = ['service', '--watch', absWatch, '--tier', tier, '--timings'];
    if (fastLink) cliArgs.push('--fast-link');
    if (opts.tweakFile) cliArgs.push('--tweak-file', path.resolve(opts.tweakFile));
    if (opts.tmetaFile) cliArgs.push('--tmeta', path.resolve(opts.tmetaFile));

    this._stopping = false;
    this._stdoutBuf = '';
    this._stderrBuf = '';
    this.state.status = 'starting';
    this.state.tier = tier;
    this.state.watchFile = absWatch;
    this.state.tweakFile = opts.tweakFile ? path.resolve(opts.tweakFile) : null;
    this.state.tmetaFile = opts.tmetaFile ? path.resolve(opts.tmetaFile) : null;
    this.state.lastError = null;
    this._renderStatusBar();

    const spec = resolveTsfgcSpawn(this.tsfgcPath, cliArgs);
    this._log(`spawning ${spec.command} ${spec.args.join(' ')}`);

    const child = spawn(spec.command, spec.args, {
      cwd: opts.cwd || path.dirname(absWatch),
      env: this.env,
      stdio: ['pipe', 'pipe', 'pipe'],
      windowsHide: true,
    });
    this._child = child;

    const readyPromise = new Promise((resolve, reject) => {
      let settled = false;
      const onWatching = (payload) => {
        if (settled) return;
        settled = true;
        cleanup();
        resolve(payload);
      };
      const onExitBeforeReady = (code) => {
        if (settled) return;
        settled = true;
        cleanup();
        reject(new Error(`tsfgc service exited before ready (code=${code}): ${this._stderrBuf.trim()}`));
      };
      const onErr = (err) => {
        if (settled) return;
        settled = true;
        cleanup();
        reject(err);
      };
      const cleanup = () => {
        this.off('watching', onWatching);
        child.off('exit', onExitBeforeReady);
        child.off('error', onErr);
      };
      this.on('watching', onWatching);
      child.once('exit', onExitBeforeReady);
      child.once('error', onErr);
    });

    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
      this._stdoutBuf += chunk;
      let nl;
      while ((nl = this._stdoutBuf.indexOf('\n')) !== -1) {
        const line = this._stdoutBuf.slice(0, nl);
        this._stdoutBuf = this._stdoutBuf.slice(nl + 1);
        this.handleTelemetryLine(line);
      }
    });

    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => {
      this._stderrBuf = (this._stderrBuf + chunk).slice(-4096);
      const lines = chunk.split(/\r?\n/);
      for (const l of lines) {
        if (l.trim()) this.handleTelemetryLine(l);
      }
    });

    child.on('exit', (code) => {
      if (this._child !== child) return;
      this._child = null;
      if (!this._stopping && !this._disposed) {
        this.state.status = 'error';
        this.state.lastError = `service exited with code ${code}`;
        this._renderStatusBar();
      }
      this.emit('stopped', { code });
    });

    return readyPromise;
  }

  async stopWatch() {
    this._stopping = true;
    const child = this._child;
    if (!child) {
      this.state.status = 'idle';
      this._renderStatusBar();
      return;
    }

    const waitExit = new Promise((resolve) => {
      if (child.exitCode !== null || child.signalCode !== null) {
        resolve();
        return;
      }
      let done = false;
      const finish = () => {
        if (done) return;
        done = true;
        clearTimeout(timer);
        resolve();
      };
      child.once('exit', finish);
      child.once('close', finish);
      const timer = setTimeout(() => {
        try { child.kill('SIGKILL'); } catch {}
        finish();
      }, 1500);
      if (typeof timer.unref === 'function') timer.unref();
    });

    try { child.kill(); } catch {}
    await waitExit;
    this._child = null;
    this.state.status = 'idle';
    this._renderStatusBar();
  }

  async dispose() {
    this._disposed = true;
    await this.stopWatch();
    try {
      if (this.statusBarItem && typeof this.statusBarItem.dispose === 'function') {
        this.statusBarItem.dispose();
      }
    } catch {}
  }
}

module.exports = {
  TsfgStatusTelemetry,
  formatStageBreakdown,
  formatTierLabel,
};
