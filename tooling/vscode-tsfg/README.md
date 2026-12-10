<!-- SPDX-License-Identifier: MIT -->

# tsfg VS Code Extension

Zero-dependency production Visual Studio Code extension for the `tsfg` (TypeScript for Games) toolchain:

- **Persistent Language Server (`lsp-client.js`)**: Content-Length framed JSON-RPC 2.0 client over stdio. Launch order: explicit `tsfg.tsfgcPath` -> explicit `tsfg.frontendPath` (`tsfg-frontend --lsp`) -> SDK `bin/tsfgc(.exe) lsp` -> SDK `bin/tsfg-frontend(.exe) --lsp` -> `TSFG_FRONTEND_EXE` (with source-checkout fallback to `tooling/tsfgc.mjs lsp` when running inside the repository without a built native binary). Provides full document sync (`didOpen`/`didChange`/`didSave`/`didClose`), live `DiagnosticCollection`, `HoverProvider`, `DefinitionProvider`, `CompletionItemProvider`, inferred-effect & hot-reload `CodeLensProvider`, and exponential-backoff automatic reconnect on server crash.
- **Hot-Reload Status Bar Telemetry (`status-telemetry.js` -> `tsfgc service --watch --timings`)**: Displays active execution tier (`VM` / `AOT` / `VM/AOT`), watching state, and the latest 5-stage patch latency breakdown (`frontendSnapshot`, `hirCoreIr`, `bytecodeEmit`, `mlirLlvmCodegen`, `lldLink`, `total`) in milliseconds.
- **Virtual Bytecode & `.tmeta` Inspectors + Live Tweak Panel (`disasm-tweak-panel.js`)**: Read-only `TextDocumentContentProvider` views for `.tbc` disassembly (`tsfg.inspectBytecode`) and `.tmeta` ECS layout (`tsfg.inspectTmeta`), plus a self-contained Webview panel (`tsfg.openTweakPanel`) editing `.tweak.json` to push live dual-column component tweaks.
- **Unified Debugger (`tsfgc dap`) & Syntax Injection (`syntaxes/tsfg.tm-language.json`)**: Launch snippets for `tsfg-dap` and TextMate highlighting for tsfg decorators (`@no_alloc`, `@no_gc`, `@no_host_io`, `@must_use`, `@system`, `@component`, `@gpu_kernel`, `@value`, `@abi`) and fixed-width scalars/views (`i8..u64`, `isize/usize`, `f16/f32/f64`, `Vec2f..Mat4f`, `ScratchSpan`).
