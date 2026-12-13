#!/usr/bin/env node
// OSR manager UI: a small web front end for manage-model-servers.
//
// Runs inside the router CT as root (manage-model-servers needs root: the
// config repo, secrets.env and the service restarts are root-only), listens on
// HTTP port 80 and runs whitelisted commands with spawn (never a shell),
// streaming their output back to the browser as NDJSON.
//
// No dependencies beyond Node.js itself (tested on Node.js 26).
//
// Environment:
//   PORT=80  HOST=0.0.0.0
//   MMS_BIN=/usr/local/bin/manage-model-servers
//   AUTH_FILE=/etc/osr-manager-ui/password   one line: the admin password
//   UI_USER=admin
//   JOB_TIMEOUT_SECONDS=1800                 apply can take several minutes
//   JOB_DIR=/var/lib/osr-manager-ui/jobs     private job output files
//   KEEP_INTERRUPTED=20                      interrupted jobs kept for review

import http from 'node:http';
import { execFile, spawn } from 'node:child_process';
import { chmodSync, closeSync, existsSync, fstatSync, mkdirSync, mkdtempSync, openSync,
  readFileSync, readSync, readdirSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { createHash, timingSafeEqual } from 'node:crypto';
import { join, dirname, extname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildArgv, catalog, parseKeyStatus, BadRequest } from './commands.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const PUBLIC = join(HERE, 'public');
const PORT = Number(process.env.PORT || 80);
const HOST = process.env.HOST || '0.0.0.0';
const MMS_BIN = process.env.MMS_BIN || '/usr/local/bin/manage-model-servers';
const AUTH_FILE = process.env.AUTH_FILE || '/etc/osr-manager-ui/password';
const UI_USER = process.env.UI_USER || 'admin';
const JOB_TIMEOUT_MS = Number(process.env.JOB_TIMEOUT_SECONDS || 1800) * 1000;
const JOB_DIR = process.env.JOB_DIR || '/var/lib/osr-manager-ui/jobs';
const KEEP_INTERRUPTED = Number(process.env.KEEP_INTERRUPTED || 20);
const MAX_BODY = 64 * 1024;
const WINDOWS = process.platform === 'win32';

// Each job gets a private directory: meta.json (redacted command, pid and its
// start time), out and err (the script's stdout and stderr, as files, so a
// UI restart never leaves the script writing to a dead pipe) and exit (its
// exit code, written by a small sh wrapper). A finished job's directory is
// removed. One left behind belongs to a job that outlived a UI restart: it is
// kept and shown in the page, while it runs and after, until dismissed.
mkdirSync(JOB_DIR, { recursive: true, mode: 0o700 });
chmodSync(JOB_DIR, 0o700);

// The wrapper's script text is constant; the program and its arguments are
// positional parameters ("$0" "$@"), never parsed as shell code.
const WRAPPER = 'code=0; "$0" "$@" || code=$?; '
  + 'printf "%s\\n" "$code" > "$OSR_JOB_DIR/exit.tmp" && mv -f "$OSR_JOB_DIR/exit.tmp" "$OSR_JOB_DIR/exit"; '
  + 'exit "$code"';

// /proc/<pid>/stat: field 3 is the state, field 22 the start time (in clock
// ticks since boot). Comparing the start time catches a recycled pid.
function procStat(pid) {
  try {
    const fields = readFileSync(`/proc/${pid}/stat`, 'utf8').split(') ').pop().split(' ');
    return { state: fields[0], start: fields[19] };
  } catch { return null; }
}
function alive(meta) {
  if (!Number.isInteger(meta.pid) || meta.pid <= 0) return false;
  try { process.kill(meta.pid, 0); } catch (e) { if (e.code !== 'EPERM') return false; }
  if (WINDOWS || !existsSync('/proc')) return true;
  const st = procStat(meta.pid);
  return !!st && st.state !== 'Z' && (!meta.pidStart || st.start === meta.pidStart);
}
function readExit(dir) {
  try {
    const code = Number(readFileSync(join(dir, 'exit'), 'utf8').trim());
    return Number.isInteger(code) ? code : null;
  } catch { return null; }
}

const interrupted = new Map();   // id -> { id, dir, meta, running, code }
for (const entry of readdirSync(JOB_DIR, { withFileTypes: true })) {
  if (!entry.isDirectory() || !entry.name.startsWith('job-')) continue;
  const dir = join(JOB_DIR, entry.name);
  let meta = null;
  try { meta = JSON.parse(readFileSync(join(dir, 'meta.json'), 'utf8')); } catch { /* never started */ }
  if (!meta) { rmSync(dir, { recursive: true, force: true }); continue; }
  const running = alive(meta);
  interrupted.set(entry.name, { id: entry.name, dir, meta, running, code: running ? null : readExit(dir) });
}
// Keep the newest finished ones; a running job is always kept.
[...interrupted.values()].filter((j) => !j.running)
  .sort((a, b) => b.meta.started - a.meta.started)
  .slice(KEEP_INTERRUPTED)
  .forEach((j) => { rmSync(j.dir, { recursive: true, force: true }); interrupted.delete(j.id); });

const sha = (s) => createHash('sha256').update(s).digest();

function loadPassword() {
  if (process.env.UI_PASSWORD) return process.env.UI_PASSWORD;
  if (!existsSync(AUTH_FILE)) return null;
  const pw = readFileSync(AUTH_FILE, 'utf8').split(/\r?\n/)[0].trim();
  return pw || null;
}
const PASSWORD = loadPassword();
if (!PASSWORD) {
  console.error(`No password: put one in ${AUTH_FILE} (or set UI_PASSWORD). Refusing to start without authentication.`);
  process.exit(1);
}
const EXPECTED = sha(`${UI_USER}:${PASSWORD}`);

// --- brute-force brake: 10 failures per address per 5 minutes ----------------
const failures = new Map();
const FAIL_LIMIT = 10;
const FAIL_WINDOW_MS = 5 * 60 * 1000;
function blocked(ip) {
  const f = failures.get(ip);
  if (!f) return false;
  if (Date.now() - f.since > FAIL_WINDOW_MS) { failures.delete(ip); return false; }
  return f.count >= FAIL_LIMIT;
}
function recordFailure(ip) {
  const f = failures.get(ip);
  if (!f || Date.now() - f.since > FAIL_WINDOW_MS) failures.set(ip, { count: 1, since: Date.now() });
  else f.count += 1;
}

function authorized(req) {
  const header = req.headers.authorization || '';
  const m = /^Basic ([A-Za-z0-9+/=]+)$/.exec(header);
  if (!m) return false;
  const given = Buffer.from(m[1], 'base64').toString('utf8');
  return timingSafeEqual(sha(given), EXPECTED);
}

// --- responses -----------------------------------------------------------------
const SECURITY_HEADERS = {
  'Content-Security-Policy': "default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
  'X-Content-Type-Options': 'nosniff',
  'X-Frame-Options': 'DENY',
  'Referrer-Policy': 'no-referrer',
  'Cache-Control': 'no-store',
};
function send(res, status, body, type = 'application/json; charset=utf-8', extra = {}) {
  const data = typeof body === 'string' || Buffer.isBuffer(body) ? body : JSON.stringify(body);
  res.writeHead(status, { ...SECURITY_HEADERS, 'Content-Type': type, ...extra });
  res.end(data);
}

const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8', '.svg': 'image/svg+xml' };
const STATIC = new Set(['/index.html', '/app.js', '/style.css']);

async function serveStatic(res, path) {
  const file = path === '/' ? '/index.html' : path;
  if (!STATIC.has(file)) return send(res, 404, { error: 'not found' });
  const body = await readFile(join(PUBLIC, file));
  send(res, 200, body, TYPES[extname(file)]);
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (c) => {
      size += c.length;
      if (size > MAX_BODY) { reject(new BadRequest('body too large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

// --- running the script ----------------------------------------------------------
let writeJob = null;   // one writing command at a time (the script also locks)
let writeNote = '';

// An interrupted writing job that is still running holds the write slot.
const adopted = [...interrupted.values()].find((j) => j.running && !j.meta.readOnly);
if (adopted) {
  writeJob = adopted.meta.program;
  writeNote = ' (started before the UI restarted)';
}
const watcher = setInterval(() => {
  for (const job of interrupted.values()) {
    if (!job.running || alive(job.meta)) continue;
    job.running = false;
    job.code = readExit(job.dir);
    console.log(`${new Date().toISOString()} interrupted job ${job.id} ended: exit ${job.code ?? 'unknown'}`);
    if (job === adopted) { writeJob = null; writeNote = ''; }
  }
}, 1000);
watcher.unref();

// Follow a job's out/err files, emitting new text. fds are opened by the
// caller (read/write for a job we start, read-only for an interrupted one).
function tailer(logs, emit) {
  const chunk = Buffer.allocUnsafe(64 * 1024);
  return (final = false) => {
    for (const log of logs) {
      const size = fstatSync(log.fd).size;
      while (log.pos < size) {
        const count = readSync(log.fd, chunk, 0, Math.min(chunk.length, size - log.pos), log.pos);
        if (!count) break;
        log.pos += count;
        const data = log.decoder.decode(chunk.subarray(0, count), { stream: true });
        if (data) emit({ type: log.type, data });
      }
      if (final) {
        const data = log.decoder.decode();
        if (data) emit({ type: log.type, data });
      }
    }
  };
}
function openLogs(dir, flags) {
  const logs = [];
  try {
    for (const type of ['out', 'err']) {
      logs.push({ type, fd: openSync(join(dir, type), flags, 0o600), pos: 0, decoder: new TextDecoder() });
    }
  } catch (e) {
    for (const log of logs) closeSync(log.fd);
    throw e;
  }
  return logs;
}
function streamHead(res) {
  res.writeHead(200, { ...SECURITY_HEADERS, 'Content-Type': 'application/x-ndjson; charset=utf-8',
    'X-Accel-Buffering': 'no' });
  return (obj) => { if (!res.destroyed && !res.writableEnded) res.write(`${JSON.stringify(obj)}\n`); };
}
// The command line as logged and as kept on disk: a webhook URL is a secret.
const redact = (argv) => (argv[0] === 'set-webhook' ? 'set-webhook [arguments redacted]' : argv.join(' '));

function run(res, { argv, stdin, readOnly }, ip) {
  if (!readOnly && writeJob) {
    return send(res, 409, { error: `"${writeJob}" is still running${writeNote}; wait for it to finish` });
  }
  const shown = argv.join(' ');
  console.log(`${new Date().toISOString()} ${ip} run: ${redact(argv)}${stdin ? ' (secret on stdin)' : ''}`);
  const jobPath = mkdtempSync(join(JOB_DIR, 'job-'));
  let logs;
  try { logs = openLogs(jobPath, 'w+'); } catch (e) { rmSync(jobPath, { recursive: true, force: true }); throw e; }
  if (!readOnly) { writeJob = argv[0]; writeNote = ''; }

  const emit = streamHead(res);
  const started = Date.now();
  emit({ type: 'start', command: shown, started });

  // Own process group (not on Windows), so a timeout stops the script and
  // whatever it started, not just the wrapper.
  const [file, args] = WINDOWS ? [MMS_BIN, argv] : ['/bin/sh', ['-c', WRAPPER, MMS_BIN, ...argv]];
  const child = spawn(file, args, {
    stdio: [stdin ? 'pipe' : 'ignore', logs[0].fd, logs[1].fd],
    detached: !WINDOWS,
    env: { ...process.env, OSR_JOB_DIR: jobPath, CONFIG_LOCK_WAIT: process.env.CONFIG_LOCK_WAIT || '5',
      TERM: 'dumb', NO_COLOR: '1' },
  });
  if (child.pid) {
    const meta = { command: redact(argv), program: argv[0], readOnly: !!readOnly, started,
      pid: child.pid, pidStart: WINDOWS ? null : procStat(child.pid)?.start ?? null };
    writeFileSync(join(jobPath, 'meta.tmp'), JSON.stringify(meta), { mode: 0o600 });
    renameSync(join(jobPath, 'meta.tmp'), join(jobPath, 'meta.json'));
  }
  if (stdin) { child.stdin.on('error', () => {}); child.stdin.end(stdin); }
  const drain = tailer(logs, emit);
  const poller = setInterval(drain, 100);

  const stop = (sig) => {
    try { if (WINDOWS) child.kill(sig); else process.kill(-child.pid, sig); } catch { /* already gone */ }
  };
  const timer = setTimeout(() => {
    emit({ type: 'err', data: `\n[manager-ui] timed out after ${JOB_TIMEOUT_MS / 1000}s; stopping it\n` });
    stop('SIGTERM');
    setTimeout(() => stop('SIGKILL'), 10_000).unref();
  }, JOB_TIMEOUT_MS);

  let finished = false;
  const finish = (code, signal, error) => {
    if (finished) return;
    finished = true;
    clearTimeout(timer);
    clearInterval(poller);
    drain(true);
    for (const log of logs) closeSync(log.fd);
    rmSync(jobPath, { recursive: true, force: true });
    if (!readOnly) { writeJob = null; writeNote = ''; }
    if (error) emit({ type: 'err', data: `[manager-ui] could not run ${MMS_BIN}: ${error.message}\n` });
    emit({ type: 'exit', code, signal });
    res.end();
    console.log(`${new Date().toISOString()} ${ip} exit ${code ?? signal}: ${argv[0]}`);
  };
  child.on('error', (e) => finish(127, null, e));
  child.on('close', (code, signal) => finish(code, signal));
  // A closed browser tab does not stop the command: half-applied config is
  // worse than a finished run nobody watched.
}

// --- interrupted jobs ---------------------------------------------------------------
function jobSummary(job) {
  return { id: job.id, command: job.meta.command, started: job.meta.started,
    readOnly: !!job.meta.readOnly, running: job.running, code: job.code };
}

// Replay an interrupted job's output, then follow it until it ends.
function follow(req, res, job) {
  const logs = openLogs(job.dir, 'r');
  const emit = streamHead(res);
  emit({ type: 'start', command: job.meta.command, started: job.meta.started, interrupted: true });
  const drain = tailer(logs, emit);
  drain();
  let closed = false;
  const done = () => {
    if (closed) return;
    closed = true;
    clearInterval(poller);
    for (const log of logs) closeSync(log.fd);
  };
  const poller = setInterval(() => {
    drain();
    if (job.running) return;
    drain(true);
    emit({ type: 'exit', code: job.code, signal: null, interrupted: true });
    done();
    res.end();
  }, job.running ? 250 : 0);
  res.on('close', done);
}

// --- API keys panel ------------------------------------------------------------------
// Which kinds have a key stored (manage-model-servers key-status). Read-only and
// quick, so it runs directly rather than as a streamed job; the keys themselves
// never leave the script.
function keyStatus(res) {
  execFile(MMS_BIN, ['key-status'], { timeout: 30_000, maxBuffer: 64 * 1024,
    env: { ...process.env, CONFIG_LOCK_WAIT: process.env.CONFIG_LOCK_WAIT || '5', TERM: 'dumb', NO_COLOR: '1' } },
  (error, stdout, stderr) => {
    if (error) {
      const why = String(stderr || error.message).trim().split('\n').slice(-3).join('\n');
      return send(res, 502, { error: `key-status failed: ${why}` });
    }
    send(res, 200, { keys: parseKeyStatus(stdout), busy: writeJob });
  });
}

function csrfOk(req) {
  // CSRF: browsers send Basic credentials to any site's form post. A JSON
  // body with a custom header needs a CORS preflight, which is never
  // answered, and a foreign Origin is refused outright.
  if (req.headers['x-osr-ui'] !== '1' || !(req.headers['content-type'] || '').startsWith('application/json')) {
    return 'missing X-OSR-UI header or JSON content type';
  }
  const origin = req.headers.origin;
  try {
    if (origin && new URL(origin).host !== req.headers.host) return 'cross-origin request refused';
  } catch { return 'bad Origin header'; }
  return null;
}

// --- the server ------------------------------------------------------------------
const server = http.createServer(async (req, res) => {
  const ip = req.socket.remoteAddress || '?';
  try {
    if (req.url === '/healthz') return send(res, 200, { ok: true });
    if (blocked(ip)) return send(res, 429, { error: 'too many failed logins; try again later' });
    if (!authorized(req)) {
      if (req.headers.authorization) recordFailure(ip);
      return send(res, 401, { error: 'authentication required' }, undefined,
        { 'WWW-Authenticate': 'Basic realm="OSR manager", charset="UTF-8"' });
    }
    failures.delete(ip);
    const url = new URL(req.url, 'http://x');

    if (req.method === 'GET' && url.pathname === '/api/commands') {
      return send(res, 200, { commands: catalog(), busy: writeJob });
    }
    if (req.method === 'GET' && url.pathname === '/api/keys') return keyStatus(res);
    if (req.method === 'GET' && url.pathname === '/api/jobs') {
      return send(res, 200, { jobs: [...interrupted.values()].map(jobSummary), busy: writeJob });
    }
    const jm = /^\/api\/jobs\/(job-[A-Za-z0-9_-]+)(\/dismiss)?$/.exec(url.pathname);
    if (jm) {
      const job = interrupted.get(jm[1]);
      if (!job) return send(res, 404, { error: 'no such job' });
      if (!jm[2] && req.method === 'GET') return follow(req, res, job);
      if (jm[2] && req.method === 'POST') {
        const refused = csrfOk(req);
        if (refused) return send(res, 403, { error: refused });
        if (job.running) return send(res, 409, { error: 'it is still running' });
        rmSync(job.dir, { recursive: true, force: true });
        interrupted.delete(job.id);
        return send(res, 200, { ok: true });
      }
      return send(res, 405, { error: 'method not allowed' });
    }
    if (url.pathname === '/api/run') {
      if (req.method !== 'POST') return send(res, 405, { error: 'POST only' });
      const refused = csrfOk(req);
      if (refused) return send(res, 403, { error: refused });
      let body;
      try { body = JSON.parse(await readBody(req)); } catch (e) {
        throw e instanceof BadRequest ? e : new BadRequest('body is not valid JSON');
      }
      return run(res, buildArgv(body), ip);
    }
    if (req.method === 'GET') return await serveStatic(res, url.pathname);
    return send(res, 405, { error: 'method not allowed' });
  } catch (e) {
    if (e instanceof BadRequest) return send(res, 400, { error: e.message });
    console.error(e);
    if (!res.headersSent) send(res, 500, { error: 'internal error' });
    else res.end();
  }
});

server.requestTimeout = 0;           // long applies stream for minutes
server.headersTimeout = 30_000;
server.listen(PORT, HOST, () => {
  console.log(`OSR manager UI on http://${HOST}:${PORT}/ (user ${UI_USER}), running ${MMS_BIN}`);
});
for (const sig of ['SIGTERM', 'SIGINT']) {
  process.on(sig, () => { server.close(); setTimeout(() => process.exit(0), 2000).unref(); });
}
