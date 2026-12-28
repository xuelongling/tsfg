// SPDX-License-Identifier: MIT
// VS Code Extension Entrypoint wiring the persistent native LSP (`tsfgc lsp` / `tsfg-frontend --lsp`), Effect CodeLens,
// `tsfgc service --watch --timings` Status Bar Telemetry, Virtual `.tbc`/`.tmeta` Inspectors,
// Live `.tweak.json` Webview Panel, `tsfg-dap` Debugger, and `tsfgc init`/`trace` Commands.
'use strict';

const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const { fileURLToPath } = require('node:url');
const { TsfgLspClient, resolveTsfgcSpawn } = require('./lsp-client.js');
const { TsfgStatusTelemetry } = require('./status-telemetry.js');
const {
  TBC_SCHEME,
  TMETA_SCHEME,
  TsfgDisasmContentProvider,
  TsfgTmetaContentProvider,
  TweakPanelController,
} = require('./disasm-tweak-panel.js');
const { StageTopologyPanelController } = require('./stage-topology-panel.js');

let activeController = null;

function resolveDefaultTsfgcPath(config) {
  const configured = config && typeof config.get === 'function' ? config.get('tsfgcPath') : null;
  if (configured && configured !== 'tsfgc') return configured;
  const sdkNative = path.resolve(__dirname, '..', '..', 'bin', process.platform === 'win32' ? 'tsfgc.exe' : 'tsfgc');
  if (fs.existsSync(sdkNative)) return sdkNative;
  const localMjs = path.resolve(__dirname, '..', 'tsfgc.mjs');
  if (fs.existsSync(localMjs)) return localMjs;
  const sdkCmd = path.resolve(__dirname, '..', '..', 'bin', 'tsfgc.cmd');
  if (fs.existsSync(sdkCmd)) return sdkCmd;
  return 'tsfgc';
}

function resolveWorkspaceRoot(vscode) {
  const folders = vscode.workspace?.workspaceFolders;
  if (Array.isArray(folders) && folders.length > 0 && folders[0]?.uri?.fsPath) {
    return folders[0].uri.fsPath;
  }
  const activePath = vscode.window?.activeTextEditor?.document?.uri?.fsPath;
  if (activePath) return path.dirname(activePath);
  return process.cwd();
}

function coerceFsPath(target, vscode) {
  if (!target) {
    return vscode.window?.activeTextEditor?.document?.uri?.fsPath || null;
  }
  if (typeof target === 'string') {
    if (target.startsWith('file://')) {
      try { return fileURLToPath(target); } catch { return target; }
    }
    return target;
  }
  if (typeof target.fsPath === 'string') return target.fsPath;
  return null;
}

/**
 * Activate the tsfg VS Code extension.
 * @param {any} context
 * @param {{ vscode?: any, env?: NodeJS.ProcessEnv, autoStartLsp?: boolean }} [overrides]
 */
function activate(context, overrides = {}) {
  const vscode = overrides.vscode || require('vscode');
  const config = vscode.workspace.getConfiguration('tsfg');
  const tsfgcPath = resolveDefaultTsfgcPath(config);
  const workspaceRoot = resolveWorkspaceRoot(vscode);
  const env = overrides.env || process.env;

  const outputChannel = typeof vscode.window.createOutputChannel === 'function'
    ? vscode.window.createOutputChannel('tsfg')
    : null;
  if (outputChannel) context.subscriptions.push(outputChannel);

  // 1. Persistent JSON-RPC 2.0 LSP Client (`tsfgc lsp` -> `tsfg-frontend --lsp` -> legacy relay)
  //    + Providers (Hover/Def/Completion/CodeLens/Diagnostics)
  const lspClient = new TsfgLspClient(vscode, {
    tsfgcPath: config.get('tsfgcPath') || 'tsfgc',
    frontendPath: config.get('frontendPath') || '',
    workspaceRoot,
    enableCodeLens: config.get('lsp.enableCodeLens') !== false,
    enableInlayHints: config.get('lsp.enableInlayHints') !== false,
    enableQuickFixes: config.get('lsp.enableQuickFixes') !== false,
    maxReconnectAttempts: config.get('lsp.maxReconnectAttempts') ?? 5,
    outputChannel,
    env,
  });
  lspClient.registerWithVsCode(context);

  // 2. Live Hot-Reload Status Bar Telemetry (`tsfgc service --watch --timings`)
  const telemetry = new TsfgStatusTelemetry(vscode, {
    tsfgcPath,
    defaultTier: config.get('hotReload.tier') || 'three_phase',
    defaultFastLink: config.get('hotReload.fastLink') !== false,
    outputChannel,
    env,
  });
  context.subscriptions.push(telemetry);

  // 3. Virtual Read-Only `.tbc` & `.tmeta` Content Providers + Live `.tweak.json` Webview Panel
  const disasmProvider = new TsfgDisasmContentProvider(vscode, { tsfgcPath, env });
  const tmetaProvider = new TsfgTmetaContentProvider(vscode, { tsfgcPath, env });
  const topologyController = new StageTopologyPanelController(vscode);
  const tweakController = new TweakPanelController(vscode, {
    defaultRelativePath: config.get('tweak.filePath') || 'tweaks/live.tweak.json',
  });
  context.subscriptions.push(
    disasmProvider,
    tmetaProvider,
    topologyController,
    tweakController,
    vscode.workspace.registerTextDocumentContentProvider(TBC_SCHEME, disasmProvider),
    vscode.workspace.registerTextDocumentContentProvider(TMETA_SCHEME, tmetaProvider),
  );

  // 4. Unified VM/AOT DAP Factory (`tsfgc dap`)
  const dapFactory = {
    createDebugAdapterDescriptor() {
      const spec = resolveTsfgcSpawn(tsfgcPath, ['dap']);
      return new vscode.DebugAdapterExecutable(spec.command, spec.args);
    },
  };
  context.subscriptions.push(vscode.debug.registerDebugAdapterDescriptorFactory('tsfg', dapFactory));

  // 5. Commands
  context.subscriptions.push(
    vscode.commands.registerCommand('tsfg.restartLanguageServer', async () => {
      await lspClient.restart();
      if (typeof vscode.window.showInformationMessage === 'function') {
        vscode.window.showInformationMessage('tsfg-lsp restarted');
      }
      return { status: 'ok', pid: lspClient.pid };
    }),

    vscode.commands.registerCommand('tsfg.inspectBytecode', async (targetArg, focusFn) => {
      const targetPath = coerceFsPath(targetArg, vscode);
      if (!targetPath) {
        if (typeof vscode.window.showErrorMessage === 'function') {
          vscode.window.showErrorMessage('tsfg: Open a .ts or .tbc file to inspect bytecode.');
        }
        return null;
      }
      const uri = disasmProvider.buildUri(targetPath, typeof focusFn === 'string' ? focusFn : null);
      disasmProvider.refresh(uri);
      const doc = await vscode.workspace.openTextDocument(uri);
      if (typeof vscode.window.showTextDocument === 'function') {
        await vscode.window.showTextDocument(doc, { preview: true, viewColumn: vscode.ViewColumn?.Beside ?? 2 });
      }
      return doc;
    }),

    vscode.commands.registerCommand('tsfg.inspectTmeta', async (targetArg) => {
      const targetPath = coerceFsPath(targetArg, vscode) || workspaceRoot;
      const uri = tmetaProvider.buildUri(targetPath);
      tmetaProvider.refresh(uri);
      const doc = await vscode.workspace.openTextDocument(uri);
      if (typeof vscode.window.showTextDocument === 'function') {
        await vscode.window.showTextDocument(doc, { preview: true, viewColumn: vscode.ViewColumn?.Beside ?? 2 });
      }
      return doc;
    }),

    vscode.commands.registerCommand('tsfg.showStageTopology', async (targetArg) => {
      if (targetArg && typeof targetArg === 'object' && targetArg.payload !== undefined && typeof targetArg.fsPath !== 'string') {
        return topologyController.openFromInput(targetArg.sourceLabel || 'inline.tmeta', targetArg.payload);
      }
      const targetPath = coerceFsPath(targetArg, vscode) || workspaceRoot;
      return topologyController.open(targetPath);
    }),

    vscode.commands.registerCommand('tsfg.openTweakPanel', async (tweakPathArg) => {
      const configuredRel = config.get('tweak.filePath') || 'tweaks/live.tweak.json';
      const resolvedPath = coerceFsPath(tweakPathArg, vscode) || path.resolve(workspaceRoot, configuredRel);
      return tweakController.open(resolvedPath);
    }),

    vscode.commands.registerCommand('tsfg.startHotReload', async (watchPathArg, opts) => {
      const targetPath = coerceFsPath(watchPathArg, vscode);
      if (!targetPath) {
        if (typeof vscode.window.showErrorMessage === 'function') {
          vscode.window.showErrorMessage('tsfg: Open a .ts file to start live hot-reload.');
        }
        return null;
      }
      return telemetry.startWatch(targetPath, opts || {});
    }),

    vscode.commands.registerCommand('tsfg.stopHotReload', async () => {
      await telemetry.stopWatch();
      return telemetry.getState();
    }),

    vscode.commands.registerCommand('tsfg.initProject', async (targetDirArg, templateArg = 'minimal', force = false) => {
      const targetDir = targetDirArg || workspaceRoot;
      const cliArgs = ['init', targetDir, '--template', templateArg];
      if (force) cliArgs.push('--force');
      const spec = resolveTsfgcSpawn(tsfgcPath, cliArgs);
      const res = spawnSync(spec.command, spec.args, { cwd: workspaceRoot, env, encoding: 'utf8', windowsHide: true });
      if (res.status !== 0) {
        throw new Error((res.stderr || res.stdout || 'tsfgc init failed').trim());
      }
      return JSON.parse(res.stdout.trim());
    }),

    vscode.commands.registerCommand('tsfg.captureTrace', async (entryArg, outPathArg, tierArg = 'vm') => {
      const entryFile = coerceFsPath(entryArg, vscode);
      if (!entryFile) throw new Error('tsfg: Open a .ts entry file to capture a trace.');
      const outFile = outPathArg || path.join(path.dirname(entryFile), `${path.basename(entryFile, '.ts')}.trace.json`);
      const spec = resolveTsfgcSpawn(tsfgcPath, ['trace', entryFile, '--tier', tierArg, '--out', outFile]);
      const res = spawnSync(spec.command, spec.args, { cwd: workspaceRoot, env, encoding: 'utf8', windowsHide: true });
      if (res.status !== 0) {
        throw new Error((res.stderr || res.stdout || 'tsfgc trace failed').trim());
      }
      return JSON.parse(res.stdout.trim());
    }),
  );

  // Start persistent LSP client in background (exposed via readyPromise for deterministic awaiting)
  const readyPromise = overrides.autoStartLsp === false
    ? Promise.resolve(null)
    : lspClient.start().catch((err) => {
        if (outputChannel) outputChannel.appendLine(`[tsfg] initial LSP start failed: ${err?.message ?? err}`);
        return null;
      });

  if (config.get('hotReload.autoStart') === true) {
    const activeTs = coerceFsPath(null, vscode);
    if (activeTs && activeTs.endsWith('.ts')) {
      telemetry.startWatch(activeTs).catch(() => {});
    }
  }

  activeController = {
    lspClient,
    telemetry,
    disasmProvider,
    tmetaProvider,
    topologyController,
    tweakController,
    readyPromise,
  };
  return activeController;
}

async function deactivate() {
  if (!activeController) return;
  const ctrl = activeController;
  activeController = null;
  await Promise.allSettled([
    ctrl.lspClient?.dispose?.(),
    ctrl.telemetry?.dispose?.(),
    Promise.resolve(ctrl.disasmProvider?.dispose?.()),
    Promise.resolve(ctrl.tmetaProvider?.dispose?.()),
    Promise.resolve(ctrl.topologyController?.dispose?.()),
    Promise.resolve(ctrl.tweakController?.dispose?.()),
  ]);
}

module.exports = { activate, deactivate };
