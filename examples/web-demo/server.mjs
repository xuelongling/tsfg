// SPDX-License-Identifier: MIT
/**
 * Zero-dependency dual-port local HTTP server for the tsfg `wasm32-web` Interactive Demo:
 *   - Isolated port   (default 4173): sets COOP/COEP headers -> `mode: "auto"` activates `shared`
 *                                     (Dedicated Engine Main Worker + SharedArrayBuffer Job Workers)
 *   - Unisolated port (default 4174): omits COOP/COEP headers -> `mode: "auto"` falls back to `single`
 *
 * Serves `runtime/web/*` directly from the repository and compiled `.wasm` / `.wasm.br` /
 * `dylink.0` patches from `examples/web-demo/out/`.
 */

import http from "node:http";
import { existsSync } from "node:fs";
import { readFile, stat } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ensureDemoAssets } from "./build-assets.mjs";
import { INDEX_HTML, STYLES_CSS } from "./ui-assets.mjs";

const DEMO_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(DEMO_DIR, "../..");
const PUBLIC_DIR = path.join(DEMO_DIR, "public");
const OUT_DIR = path.join(DEMO_DIR, "out");
const RUNTIME_WEB_DIR = path.join(REPO_ROOT, "runtime", "web");

const MIME_TYPES = {
  ".html": "text/html; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".wasm": "application/wasm",
  ".br": "application/octet-stream",
  ".svg": "image/svg+xml",
};

function parseArgs(argv) {
  const opts = {
    host: "127.0.0.1",
    isolatedPort: 4173,
    unisolatedPort: 4174,
    rebuild: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--host" && argv[i + 1]) opts.host = argv[++i];
    else if (arg === "--isolated-port" && argv[i + 1]) opts.isolatedPort = Number(argv[++i]);
    else if (arg === "--unisolated-port" && argv[i + 1]) opts.unisolatedPort = Number(argv[++i]);
    else if (arg === "--rebuild") opts.rebuild = true;
  }
  return opts;
}

function safeResolve(baseDir, relPath) {
  const normalized = path.normalize(relPath).replace(/^([/\\])+/, "");
  const full = path.resolve(baseDir, normalized);
  if (!full.startsWith(baseDir + path.sep) && full !== baseDir) {
    return null;
  }
  return full;
}

function createDemoServer({ isolated, manifest, peerUrls }) {
  return http.createServer(async (req, res) => {
    try {
      const reqUrl = new URL(req.url || "/", "http://localhost");
      let pathname;
      try {
        pathname = decodeURIComponent(reqUrl.pathname);
      } catch (decodeErr) {
        if (decodeErr instanceof URIError) {
          res.writeHead(400, { "Content-Type": "text/plain; charset=utf-8" });
          res.end("Bad Request: malformed URI encoding");
          return;
        }
        throw decodeErr;
      }

      const baseHeaders = {
        "Cache-Control": "no-store",
        ...(isolated
          ? {
              "Cross-Origin-Opener-Policy": "same-origin",
              "Cross-Origin-Embedder-Policy": "require-corp",
              "Cross-Origin-Resource-Policy": "same-origin",
            }
          : {}),
      };

      if (pathname === "/api/meta") {
        const body = JSON.stringify({
          isolated,
          peerUrls,
          manifest,
        });
        res.writeHead(200, {
          ...baseHeaders,
          "Content-Type": "application/json; charset=utf-8",
        });
        res.end(body);
        return;
      }

      let filePath = null;
      let forceBrotli = false;

      if (pathname === "/" || pathname === "/index.html") {
        const body = Buffer.from(INDEX_HTML, "utf8");
        res.writeHead(200, {
          ...baseHeaders,
          "Content-Type": MIME_TYPES[".html"],
          "Content-Length": body.byteLength,
        });
        res.end(body);
        return;
      }
      if (pathname === "/styles.css") {
        const body = Buffer.from(STYLES_CSS, "utf8");
        res.writeHead(200, {
          ...baseHeaders,
          "Content-Type": MIME_TYPES[".css"],
          "Content-Length": body.byteLength,
        });
        res.end(body);
        return;
      }
      if (pathname.startsWith("/runtime/web/")) {
        filePath = safeResolve(RUNTIME_WEB_DIR, pathname.slice("/runtime/web/".length));
      } else if (pathname.startsWith("/out/")) {
        const rel = pathname.slice("/out/".length);
        const candidate = safeResolve(OUT_DIR, rel);
        if (candidate) {
          // Serve precompressed `.wasm.br` transparently when browser accepts brotli & file exists.
          const acceptEnc = String(req.headers["accept-encoding"] || "");
          if (
            rel.endsWith(".wasm") &&
            acceptEnc.includes("br") &&
            reqUrl.searchParams.get("raw") !== "1" &&
            existsSync(`${candidate}.br`)
          ) {
            filePath = `${candidate}.br`;
            forceBrotli = true;
          } else {
            filePath = candidate;
          }
        }
      } else {
        filePath = safeResolve(PUBLIC_DIR, pathname);
      }

      if (!filePath) {
        res.writeHead(404, { ...baseHeaders, "Content-Type": "text/plain; charset=utf-8" });
        res.end(`Not Found: ${pathname}`);
        return;
      }

      let st = null;
      try {
        st = await stat(filePath);
      } catch {
        st = null;
      }
      if (!st || !st.isFile()) {
        res.writeHead(404, { ...baseHeaders, "Content-Type": "text/plain; charset=utf-8" });
        res.end(`Not Found: ${pathname}`);
        return;
      }

      const data = await readFile(filePath);
      const ext = forceBrotli ? ".wasm" : path.extname(filePath).toLowerCase();
      const contentType = MIME_TYPES[ext] || "application/octet-stream";

      res.writeHead(200, {
        ...baseHeaders,
        "Content-Type": contentType,
        ...(forceBrotli ? { "Content-Encoding": "br" } : {}),
        "Content-Length": data.byteLength,
      });
      res.end(data);
    } catch (err) {
      res.writeHead(500, { "Content-Type": "text/plain; charset=utf-8" });
      res.end(`Server error: ${err instanceof Error ? err.message : String(err)}`);
    }
  });
}

function listenServer(server, port, host) {
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, host, () => {
      server.off("error", reject);
      const addr = server.address();
      resolve(typeof addr === "object" && addr ? addr.port : port);
    });
  });
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const manifest = await ensureDemoAssets({ force: opts.rebuild });

  const peerUrls = {
    isolated: `http://${opts.host}:${opts.isolatedPort}/`,
    unisolated: `http://${opts.host}:${opts.unisolatedPort}/`,
  };

  const isolatedServer = createDemoServer({ isolated: true, manifest, peerUrls });
  const unisolatedServer = createDemoServer({ isolated: false, manifest, peerUrls });

  const isoPort = await listenServer(isolatedServer, opts.isolatedPort, opts.host);
  const unisoPort = await listenServer(unisolatedServer, opts.unisolatedPort, opts.host);

  peerUrls.isolated = `http://${opts.host}:${isoPort}/`;
  peerUrls.unisolated = `http://${opts.host}:${unisoPort}/`;

  console.log("");
  console.log("tsfg wasm32-web Interactive Demo Server is running:");
  console.log(`  [COOP/COEP -> shared多线程]  ${peerUrls.isolated}`);
  console.log(`  [无隔离头   -> single单线程] ${peerUrls.unisolated}`);
  console.log("");
  console.log(
    `  single: ${(manifest.runtimes.single.rawBytes / 1024).toFixed(1)} KiB (.wasm) / ${(manifest.runtimes.single.brotliBytes / 1024).toFixed(1)} KiB (.wasm.br)`,
  );
  console.log(
    `  shared: ${(manifest.runtimes.shared.rawBytes / 1024).toFixed(1)} KiB (.wasm) / ${(manifest.runtimes.shared.brotliBytes / 1024).toFixed(1)} KiB (.wasm.br)`,
  );
  console.log("  Press Ctrl+C to stop.");

  const shutdown = () => {
    isolatedServer.close();
    unisolatedServer.close();
    process.exit(0);
  };
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
