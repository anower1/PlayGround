#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$PROJECT_DIR"
PORT="${PORT:-3000}"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT > 0 && PORT < 65536 )) || { echo 'PORT must be between 1 and 65535.' >&2; exit 1; }
run() { /usr/bin/time -p "$@"; }

BUILD_DIR="$PROJECT_DIR/dist"
if [[ -f "$PROJECT_DIR/package.json" ]]; then
  if [[ -f "$PROJECT_DIR/package-lock.json" ]]; then
    run npm ci --no-audit --no-fund
  else
    run npm install --no-audit --no-fund
  fi
  if run node -e 'const p=require(process.argv[1]); process.exit(p.scripts?.build ? 0 : 1)' "$PROJECT_DIR/package.json"; then
    run npm run build
  else
    echo 'package.json must define a build script that produces dist/index.html.' >&2
    exit 1
  fi
elif [[ -f "$PROJECT_DIR/index.html" ]]; then
  run rm -rf "$BUILD_DIR"
  run mkdir -p "$BUILD_DIR"
  run tar -C "$PROJECT_DIR" --exclude='./.git' --exclude='./node_modules' --exclude='./dist' -cf - . | tar -C "$BUILD_DIR" -xf -
else
  echo 'No application source found: provide package.json with a build script or index.html.' >&2
  exit 1
fi

[[ -f "$BUILD_DIR/index.html" ]] || { echo "Build output is missing $BUILD_DIR/index.html." >&2; exit 1; }

# Publish the deployment contract for the worker/controller, not inside the app source.
METADATA_DIR="${OPENCODE_WEB_DIR:-${RUNNER_TEMP:-/home/runner/work/_temp}/omgithub-web}"
run mkdir -p "$METADATA_DIR"
run node -e 'const fs=require("node:fs"); fs.writeFileSync(process.argv[1], JSON.stringify({project:process.argv[2],directory:process.argv[3]}))' \
  "$METADATA_DIR/deployment-output.json" "$PROJECT_DIR" "$BUILD_DIR"

export SERVE_DIR="$BUILD_DIR" PORT
# Keep the server in the foreground so the controller can manage its lifecycle.
run node --input-type=module <<'NODE'
import { createServer } from 'node:http'
import { createReadStream, existsSync, statSync } from 'node:fs'
import { extname, resolve, sep } from 'node:path'

const root = resolve(process.env.SERVE_DIR)
const types = { '.html': 'text/html; charset=utf-8', '.css': 'text/css; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.mjs': 'text/javascript; charset=utf-8', '.json': 'application/json; charset=utf-8', '.svg': 'image/svg+xml', '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.webp': 'image/webp', '.glb': 'model/gltf-binary', '.wasm': 'application/wasm' }
const server = createServer((req, res) => {
  let pathname
  try { pathname = decodeURIComponent(new URL(req.url, 'http://localhost').pathname) }
  catch { res.writeHead(400).end('Bad request'); return }
  let file = resolve(root, `.${pathname}`)
  if (file !== root && !file.startsWith(root + sep)) { res.writeHead(403).end('Forbidden'); return }
  if (existsSync(file) && statSync(file).isDirectory()) file = resolve(file, 'index.html')
  if (!existsSync(file)) file = resolve(root, 'index.html')
  if (!existsSync(file)) { res.writeHead(404).end('Not found'); return }
  res.setHeader('Content-Type', types[extname(file).toLowerCase()] || 'application/octet-stream')
  res.setHeader('Cache-Control', 'no-cache')
  createReadStream(file).on('error', () => { if (!res.headersSent) res.writeHead(500); res.end('Read error') }).pipe(res)
})
server.listen(Number(process.env.PORT), '0.0.0.0', () => console.log(`Serving ${root} on port ${process.env.PORT}`))
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => server.close(() => process.exit(0)))
NODE
