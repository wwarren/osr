// node --test tools/manager-ui/manager-ui.test.mjs
// Unit tests for the argv builder, and an end-to-end run of server.mjs against
// a fake manage-model-servers that echoes its argv and stdin.
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, chmodSync, existsSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { buildArgv, parseKeyStatus, BadRequest } from './commands.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const bad = (req) => assert.throws(() => buildArgv(req), BadRequest);

test('read-only commands get no --yes', () => {
  assert.deepEqual(buildArgv({ command: 'status' }).argv, ['status']);
});

test('add splits addresses and maps options', () => {
  const { argv, stdin } = buildArgv({ command: 'add', args: [' 10.0.0.55  lmstudio://10.0.0.9:1234 '],
    options: { tier: 'large,small', type: 'lmstudio', apply: true, noProbe: true } });
  assert.deepEqual(argv, ['add', '10.0.0.55', 'lmstudio://10.0.0.9:1234', '--tier', 'large,small',
    '--type', 'lmstudio', '--no-probe', '--apply', '--yes']);
  assert.equal(stdin, null);
});

test('secrets go to stdin twice and never get --yes', () => {
  const r = buildArgv({ command: 'set-kind-token', args: ['maya'], secret: 'abc.DEF-123' });
  assert.deepEqual(r.argv, ['set-maya-token']);
  assert.equal(r.stdin, 'abc.DEF-123\nabc.DEF-123\n');
  assert.deepEqual(buildArgv({ command: 'set-cloud-key', args: ['openai'], off: true }).argv,
    ['set-cloud-key', 'openai', '--off']);
  bad({ command: 'set-cloud-key', args: ['openai'] });
  bad({ command: 'set-cloud-key', args: ['openai'], secret: 'has space' });
});

test('key-status is read-only and its output is parsed strictly', () => {
  assert.deepEqual(buildArgv({ command: 'key-status' }), { argv: ['key-status'], stdin: null, readOnly: true });
  const keys = parseKeyStatus([
    'kindi\tKindi\tKINDI_API_KEY\tset\t2',
    'maya\tMaya\tMAYA_API_KEY\tunset\t0',
    'ollama\tOllama\tOLLAMA_KEY\tset\t1',          // not a keyed kind
    'strata\tStrata\tSTRATA_API_KEY\tsk-leak\t1',   // a value where set|unset belongs
    'basalt\tBasalt\tBASALT_API_KEY\tset',          // a field short
    'ERROR: something', '',
  ].join('\n'));
  assert.deepEqual(keys, [
    { kind: 'kindi', label: 'Kindi', env: 'KINDI_API_KEY', set: true, servers: 2 },
    { kind: 'maya', label: 'Maya', env: 'MAYA_API_KEY', set: false, servers: 0 },
  ]);
});

test('turning off FreeLLMAPI replaces its required URL with --off', () => {
  const r = buildArgv({ command: 'set-freellmapi', args: [''], off: true,
    options: { apply: true } });
  assert.deepEqual(r.argv, ['set-freellmapi', '--off', '--apply']);
  assert.equal(r.stdin, null);
  assert.deepEqual(buildArgv({ command: 'set-freellmapi', args: ['http://host:3001'],
    secret: 'freellmapi-123' }).argv, ['set-freellmapi', 'http://host:3001']);
});

test('option injection and unknown things are refused', () => {
  bad({ command: 'rm' });
  bad({ command: '__proto__' });
  bad({ command: 'add', args: ['--force'] });
  bad({ command: 'set-model', args: ['large', '--all'] });
  bad({ command: 'set-model', args: ['huge', 'qwen3:32b'] });
  bad({ command: 'set-model', args: ['large', 'a b'] });
  bad({ command: 'list', options: { apply: true } });
  bad({ command: 'set-kind-token', args: ['ollama'], secret: 'x' });
  bad({ command: 'add', args: ['10.0.0.1\n--all'] });
  bad({ command: 'add', args: ['1.2.3.4'], options: { tier: 'huge' } });
});

test('allowed dash values pass', () => {
  assert.deepEqual(buildArgv({ command: 'set-keepalive', args: ['-1'] }).argv, ['set-keepalive', '-1', '--yes']);
  assert.deepEqual(buildArgv({ command: 'set-keepalive', args: [''] }).argv, ['set-keepalive', '', '--yes']);
  assert.deepEqual(buildArgv({ command: 'set-cloud-models', args: ['gemini', '--off'] }).argv,
    ['set-cloud-models', 'gemini', '--off', '--yes']);
  assert.deepEqual(buildArgv({ command: 'set-api-key', args: ['--generate'] }).argv, ['set-api-key', '--generate', '--yes']);
  assert.deepEqual(buildArgv({ command: 'set-webhook', args: [''], off: true }).argv, ['set-webhook', '', '--yes']);
  assert.deepEqual(buildArgv({ command: 'set-webhook', args: [''], options: { channel: 'ops' } }).argv,
    ['set-webhook', '--channel', 'ops', '--yes']);
  assert.deepEqual(buildArgv({ command: 'commit', args: ['tier change for qwen'] }).argv,
    ['commit', 'tier change for qwen', '--yes']);
});

// --- end to end ------------------------------------------------------------------
function startServer(env) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [join(HERE, 'server.mjs')], { env: { ...process.env, ...env } });
    let log = '';
    child.managerLog = () => log;
    child.stdout.on('data', (d) => { log += d; if (log.includes('manager UI on')) resolve(child); });
    child.stderr.on('data', (d) => { log += d; });
    child.on('exit', (code) => reject(new Error(`server exited ${code}: ${log}`)));
  });
}

test('server: auth, CSRF guard and streamed run', { skip: process.platform === 'win32' }, async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'mui-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fake = join(dir, 'mms');
  writeFileSync(fake, '#!/usr/bin/env bash\necho "argv:$*"\nif [ ! -t 0 ]; then read -r a || true; echo "stdin:$a"; fi\necho "to-stderr" >&2\nexit 3\n');
  chmodSync(fake, 0o755);
  const port = 20000 + Math.floor(Math.random() * 20000);
  const srv = await startServer({ PORT: String(port), HOST: '127.0.0.1', MMS_BIN: fake,
    UI_PASSWORD: 'pw-test', JOB_DIR: join(dir, 'jobs') });
  t.after(() => srv.kill());
  const base = `http://127.0.0.1:${port}`;
  const auth = { Authorization: `Basic ${Buffer.from('admin:pw-test').toString('base64')}` };

  assert.equal((await fetch(`${base}/healthz`)).status, 200);
  assert.equal((await fetch(`${base}/`)).status, 401);
  assert.equal((await fetch(`${base}/`, { headers: { Authorization: 'Basic eDp5' } })).status, 401);
  const page = await fetch(`${base}/`, { headers: auth });
  assert.equal(page.status, 200);
  assert.match(page.headers.get('content-security-policy'), /default-src 'self'/);
  assert.equal((await fetch(`${base}/../server.mjs`, { headers: auth })).status, 404);
  const cat = await (await fetch(`${base}/api/commands`, { headers: auth })).json();
  assert.ok(cat.commands.some((c) => c.name === 'add'));

  const body = JSON.stringify({ command: 'set-kind-token', args: ['strata'], secret: 's3cret' });
  assert.equal((await fetch(`${base}/api/run`, { method: 'POST', headers: { ...auth, 'Content-Type': 'application/json' }, body })).status, 403);
  assert.equal((await fetch(`${base}/api/run`, { method: 'POST', headers: { ...auth, 'Content-Type': 'application/json', 'X-OSR-UI': '1', Origin: 'http://evil.example' }, body })).status, 403);
  assert.equal((await fetch(`${base}/api/run`, { method: 'POST', headers: { ...auth, 'Content-Type': 'application/json', 'X-OSR-UI': '1' }, body: '{"command":"add","args":["--all"]}' })).status, 400);

  const res = await fetch(`${base}/api/run`, { method: 'POST', headers: { ...auth, 'Content-Type': 'application/json', 'X-OSR-UI': '1' }, body });
  assert.equal(res.status, 200);
  const msgs = (await res.text()).trim().split('\n').map((l) => JSON.parse(l));
  const out = msgs.filter((m) => m.type === 'out').map((m) => m.data).join('');
  assert.match(out, /^argv:set-strata-token$/m);
  assert.match(out, /^stdin:s3cret$/m);
  assert.ok(msgs.some((m) => m.type === 'err' && m.data.includes('to-stderr')));
  assert.deepEqual(msgs.at(-1), { type: 'exit', code: 3, signal: null });

  const webhook = await fetch(`${base}/api/run`, { method: 'POST',
    headers: { ...auth, 'Content-Type': 'application/json', 'X-OSR-UI': '1' },
    body: JSON.stringify({ command: 'set-webhook', args: ['https://mm.example/hooks/private-token'] }) });
  await webhook.text();
  assert.doesNotMatch(srv.managerLog(), /private-token/);
});

test('server: /api/keys reports key-status and needs a login', { skip: process.platform === 'win32' }, async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'mui-keys-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fake = join(dir, 'mms');
  writeFileSync(fake, '#!/usr/bin/env bash\n[ "$*" = key-status ] || { echo "unexpected: $*" >&2; exit 2; }\n'
    + 'printf "kindi\\tKindi\\tKINDI_API_KEY\\tset\\t1\\nmaya\\tMaya\\tMAYA_API_KEY\\tunset\\t0\\n"\n');
  chmodSync(fake, 0o755);
  const port = 20000 + Math.floor(Math.random() * 20000);
  const srv = await startServer({ PORT: String(port), HOST: '127.0.0.1', MMS_BIN: fake,
    UI_PASSWORD: 'pw-test', JOB_DIR: join(dir, 'jobs') });
  t.after(() => srv.kill());
  const base = `http://127.0.0.1:${port}`;
  assert.equal((await fetch(`${base}/api/keys`)).status, 401);
  const res = await fetch(`${base}/api/keys`, { headers: { Authorization: `Basic ${Buffer.from('admin:pw-test').toString('base64')}` } });
  assert.equal(res.status, 200);
  const data = await res.json();
  assert.deepEqual(data.keys.map((k) => [k.kind, k.set, k.servers]), [['kindi', true, 1], ['maya', false, 0]]);

  // A failing script is reported, not swallowed.
  writeFileSync(fake, '#!/usr/bin/env bash\necho "ERROR: no config" >&2\nexit 1\n');
  const failed = await fetch(`${base}/api/keys`, { headers: { Authorization: `Basic ${Buffer.from('admin:pw-test').toString('base64')}` } });
  assert.equal(failed.status, 502);
  assert.match((await failed.json()).error, /no config/);
});

test('a job that outlives a UI restart is adopted, shown and dismissible',
  { skip: process.platform === 'win32' }, async (t) => {
    const dir = mkdtempSync(join(tmpdir(), 'mui-restart-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const fake = join(dir, 'mms');
    const done = join(dir, 'done');
    writeFileSync(fake, '#!/usr/bin/env bash\necho started\nsleep 1.5\necho finished\necho warn >&2\nprintf done > "$FAKE_DONE"\nexit 4\n');
    chmodSync(fake, 0o755);
    const jobDir = join(dir, 'jobs');
    // A directory without meta.json never started; startup removes it.
    mkdirSync(join(jobDir, 'job-stale0'), { recursive: true });
    const port = 20000 + Math.floor(Math.random() * 20000);
    const env = { PORT: String(port), HOST: '127.0.0.1', MMS_BIN: fake,
      UI_PASSWORD: 'pw-test', JOB_DIR: jobDir, FAKE_DONE: done };
    const base = `http://127.0.0.1:${port}`;
    const headers = { Authorization: `Basic ${Buffer.from('admin:pw-test').toString('base64')}`,
      'Content-Type': 'application/json', 'X-OSR-UI': '1' };

    const srv = await startServer(env);
    t.after(() => srv.kill('SIGKILL'));
    const res = await fetch(`${base}/api/run`, { method: 'POST', headers, body: JSON.stringify({ command: 'apply' }) });
    assert.equal(res.status, 200);
    await new Promise((resolve) => setTimeout(resolve, 300));   // let it print "started"
    srv.kill('SIGKILL');
    if (srv.exitCode === null) await new Promise((resolve) => srv.once('exit', resolve));

    const restarted = await startServer(env);
    t.after(() => restarted.kill());
    assert.ok(!existsSync(join(jobDir, 'job-stale0')), 'a job directory without meta.json is removed');

    let { jobs } = await (await fetch(`${base}/api/jobs`, { headers })).json();
    assert.equal(jobs.length, 1);
    assert.equal(jobs[0].command, 'apply --yes');
    assert.equal(jobs[0].running, true);

    // It still holds the write slot, and cannot be dismissed while it runs.
    const busy = await fetch(`${base}/api/run`, { method: 'POST', headers, body: JSON.stringify({ command: 'apply' }) });
    assert.equal(busy.status, 409);
    assert.match((await busy.json()).error, /before the UI restarted/);
    assert.equal((await fetch(`${base}/api/jobs/${jobs[0].id}/dismiss`, { method: 'POST', headers, body: '{}' })).status, 409);

    // Following it replays what it printed before the restart and what came after.
    const follow = await fetch(`${base}/api/jobs/${jobs[0].id}`, { headers });
    const msgs = (await follow.text()).trim().split('\n').map((line) => JSON.parse(line));
    assert.equal(msgs[0].type, 'start');
    assert.equal(msgs[0].interrupted, true);
    const text = msgs.filter((m) => m.type === 'out').map((m) => m.data).join('');
    assert.match(text, /started\nfinished/);
    assert.ok(msgs.some((m) => m.type === 'err' && m.data.includes('warn')));
    assert.deepEqual(msgs.at(-1), { type: 'exit', code: 4, signal: null, interrupted: true });
    assert.ok(existsSync(done));

    // Finished: the write slot is free, the job is kept until dismissed.
    ({ jobs } = await (await fetch(`${base}/api/jobs`, { headers })).json());
    assert.deepEqual([jobs[0].running, jobs[0].code], [false, 4]);
    assert.equal((await fetch(`${base}/api/jobs/${jobs[0].id}/dismiss`, { method: 'POST', headers: { ...headers, 'X-OSR-UI': '' }, body: '{}' })).status, 403);
    assert.equal((await fetch(`${base}/api/jobs/${jobs[0].id}/dismiss`, { method: 'POST', headers, body: '{}' })).status, 200);
    assert.deepEqual((await (await fetch(`${base}/api/jobs`, { headers })).json()).jobs, []);
    assert.deepEqual(readdirSync(jobDir), []);
  });

test('a timeout stops the script and what it started', { skip: process.platform === 'win32' }, async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'mui-timeout-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fake = join(dir, 'mms');
  const pidFile = join(dir, 'pid');
  writeFileSync(fake, '#!/usr/bin/env bash\nsleep 30 &\necho $! > "$FAKE_PID"\nwait\n');
  chmodSync(fake, 0o755);
  const port = 20000 + Math.floor(Math.random() * 20000);
  const srv = await startServer({ PORT: String(port), HOST: '127.0.0.1', MMS_BIN: fake, UI_PASSWORD: 'pw-test',
    JOB_DIR: join(dir, 'jobs'), JOB_TIMEOUT_SECONDS: '1', FAKE_PID: pidFile });
  t.after(() => srv.kill());
  const res = await fetch(`http://127.0.0.1:${port}/api/run`, { method: 'POST',
    headers: { Authorization: `Basic ${Buffer.from('admin:pw-test').toString('base64')}`,
      'Content-Type': 'application/json', 'X-OSR-UI': '1' }, body: JSON.stringify({ command: 'status' }) });
  const msgs = (await res.text()).trim().split('\n').map((line) => JSON.parse(line));
  assert.equal(msgs.at(-1).signal, 'SIGTERM');
  const pid = Number(readFileSync(pidFile, 'utf8'));
  assert.throws(() => process.kill(pid, 0), 'the script\'s own child is stopped too');
});

test('server streams file-backed output and removes job files on Windows',
  { skip: process.platform !== 'win32' }, async (t) => {
    const dir = mkdtempSync(join(tmpdir(), 'mui-win-'));
    t.after(() => rmSync(dir, { recursive: true, force: true }));
    const port = 20000 + Math.floor(Math.random() * 20000);
    const jobDir = join(dir, 'jobs');
    const srv = await startServer({ PORT: String(port), HOST: '127.0.0.1',
      MMS_BIN: join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'where.exe'),
      UI_PASSWORD: 'pw-test', JOB_DIR: jobDir });
    t.after(() => srv.kill());
    const res = await fetch(`http://127.0.0.1:${port}/api/run`, { method: 'POST',
      headers: { Authorization: `Basic ${Buffer.from('admin:pw-test').toString('base64')}`,
        'Content-Type': 'application/json', 'X-OSR-UI': '1' },
      body: JSON.stringify({ command: 'status' }) });
    assert.equal(res.status, 200);
    const msgs = (await res.text()).trim().split('\n').map((line) => JSON.parse(line));
    assert.ok(msgs.some((msg) => msg.type === 'out' || msg.type === 'err'));
    assert.equal(msgs.at(-1).type, 'exit');
    assert.deepEqual(readdirSync(jobDir), []);
  });
