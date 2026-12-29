// SPDX-License-Identifier: MIT
// JSON-RPC Client & Live File Watcher for `.tmeta` Dual-Layer ECS Parameter Tweaking (`--serve`).
import { watch } from 'node:fs';
import { readFile } from 'node:fs/promises';
import path from 'node:path';

export function normalizeTweakPacket(tweakPacket) {
  if (Array.isArray(tweakPacket)) {
    return { tweaks: tweakPacket };
  }
  if (!tweakPacket || typeof tweakPacket !== 'object') {
    throw new TypeError('r09-tweak-type-range: tweak packet must be an object or array');
  }
  const out = {};
  if (Array.isArray(tweakPacket.tweaks)) out.tweaks = tweakPacket.tweaks;
  if (tweakPacket.components && typeof tweakPacket.components === 'object' && !Array.isArray(tweakPacket.components)) {
    out.components = tweakPacket.components;
  }
  return out;
}

export async function sendEcsJsonRpc(session, method, params = {}) {
  if (session._stopped) {
    throw new Error('ts-live-hot-reload: session has been stopped');
  }
  session._rpcSeq = (session._rpcSeq ?? 0) + 1;
  return session._send({
    jsonrpc: '2.0',
    id: session._rpcSeq,
    method,
    params,
  });
}

export async function applyTmetaTweakRpc(session, tweakPacket) {
  const params = normalizeTweakPacket(tweakPacket);
  return sendEcsJsonRpc(session, 'tweak_components', params);
}

export async function loadEcsTmetaRpc(session, tmetaOrPath) {
  if (typeof tmetaOrPath === 'string') {
    return sendEcsJsonRpc(session, 'ecs_load_tmeta', { tmetaPath: path.resolve(tmetaOrPath) });
  }
  if (Buffer.isBuffer(tmetaOrPath) || tmetaOrPath instanceof Uint8Array) {
    return sendEcsJsonRpc(session, 'ecs_load_tmeta', { tmetaBytesUtf8: Buffer.from(tmetaOrPath).toString('utf8') });
  }
  if (tmetaOrPath && typeof tmetaOrPath === 'object') {
    if (Buffer.isBuffer(tmetaOrPath.bytes) || tmetaOrPath.bytes instanceof Uint8Array) {
      return sendEcsJsonRpc(session, 'ecs_load_tmeta', { tmetaBytesUtf8: Buffer.from(tmetaOrPath.bytes).toString('utf8') });
    }
    if (Array.isArray(tmetaOrPath.payload?.types)) {
      return sendEcsJsonRpc(session, 'ecs_load_tmeta', { types: tmetaOrPath.payload.types });
    }
    if (Array.isArray(tmetaOrPath.types)) {
      return sendEcsJsonRpc(session, 'ecs_load_tmeta', { types: tmetaOrPath.types });
    }
  }
  throw new TypeError('r04-tmeta-invalid: unsupported tmeta input for loadEcsTmeta');
}

export function closeTweakWatcher(session) {
  if (session._tweakWatchTimer) {
    clearTimeout(session._tweakWatchTimer);
    session._activeTimers.delete(session._tweakWatchTimer);
    session._tweakWatchTimer = null;
  }
  if (session._tweakWatcher) {
    try {
      session._tweakWatcher.close();
    } catch {}
    session._tweakWatcher = null;
  }
}

export function watchTweakFileOnSession(session, tweakFilePath, opts = {}) {
  if (session._stopped) return null;
  closeTweakWatcher(session);

  const absPath = path.resolve(tweakFilePath);
  const debounceMs = opts.debounceMs ?? 60;
  let inFlight = Promise.resolve();

  const applyFromDisk = () => {
    inFlight = inFlight.then(async () => {
      if (session._stopped) return;
      try {
        const raw = await readFile(absPath, 'utf8');
        if (session._stopped || !raw.trim()) return;
        const packet = JSON.parse(raw);
        if (session._stopped) return;
        const outcome = await session.applyTmetaTweak(packet);
        if (opts.onTweak && !session._stopped) opts.onTweak(outcome);
      } catch (err) {
        if (opts.onError && !session._stopped) opts.onError(err);
      }
    });
  };

  session._tweakWatcher = watch(absPath, () => {
    if (session._stopped) return;
    if (session._tweakWatchTimer) {
      clearTimeout(session._tweakWatchTimer);
      session._activeTimers.delete(session._tweakWatchTimer);
    }
    const t = setTimeout(() => {
      session._activeTimers.delete(t);
      if (session._tweakWatchTimer === t) session._tweakWatchTimer = null;
      if (session._stopped) return;
      applyFromDisk();
    }, debounceMs);
    session._tweakWatchTimer = t;
    session._activeTimers.add(t);
  });

  if (opts.applyInitial) {
    applyFromDisk();
  }
  return session._tweakWatcher;
}
