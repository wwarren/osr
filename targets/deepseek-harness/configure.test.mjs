import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';

const script = fileURLToPath(new URL('./configure.mjs', import.meta.url));

async function withRouter(run, onMcp, onWhoami) {
  const server = createServer((request, response) => {
    if (request.headers.authorization !== 'Bearer test-secret') {
      response.writeHead(401).end(); return;
    }
    response.setHeader('Content-Type', 'application/json');
    if (request.url === '/v1/models') {
      response.end(JSON.stringify({ data: [
        { id: 'auto', owned_by: 'router' }, { id: 'code-model' }, { id: 'chat-only' },
      ] }));
    } else if (request.url === '/routing/inventory') {
      response.end(JSON.stringify({ models: [
        { name: 'code-model', tools: true, context_length: 65536 },
        { name: 'chat-only', tools: false, context_length: 65536 },
      ] }));
    } else if (request.url === '/mcp' && request.method === 'POST' && onMcp) {
      onMcp(request, response);
    } else if (request.url === '/osr/v1/whoami' && onWhoami) {
      onWhoami(request, response);
    } else {
      response.writeHead(404).end();
    }
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const dir = await mkdtemp(join(tmpdir(), 'osr-dsh-'));
  try { await run(`http://127.0.0.1:${server.address().port}`, dir); }
  finally {
    await new Promise(resolve => server.close(resolve));
    await rm(dir, { recursive: true, force: true });
  }
}

async function invoke(args, env = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [script, ...args], {
      env: { ...process.env, OSR_API_KEY: 'test-secret', ...env },
      windowsHide: true,
    });
    let stdout = '', stderr = '';
    child.stdout.on('data', data => { stdout += data; });
    child.stderr.on('data', data => { stderr += data; });
    child.on('error', reject);
    child.on('close', code => resolve({ code, stdout, stderr }));
  });
}

test('generates a model route and keeps the secret out of the overlay', async () => {
  await withRouter(async (router, dir) => {
    const output = join(dir, 'osr.patch.yml');
    const args = ['--router-url', router, '--model', 'code-model', '--output', output];
    const result = await invoke(args);
    assert.equal(result.code, 0, result.stderr);
    const yaml = await readFile(output, 'utf8');
    assert.match(yaml, /provider: osr/);
    assert.match(yaml, /apiKeyEnv: OSR_API_KEY/);
    assert.match(yaml, /maxTokensField: max_tokens/);
    assert.match(yaml, /model: "code-model"/);
    // The Web UI lists the default first, then auto; never a model without tools.
    assert.match(yaml, /models:\n {10}- id: "code-model"\n {12}contextWindow: 32768\n {12}maxTokens: 8192\n {10}- id: "auto"\n/);
    assert.doesNotMatch(yaml, /chat-only/);
    assert.match(result.stdout, /Web UI models: code-model, auto \(default code-model\)/);
    assert.doesNotMatch(yaml, /test-secret/);
    assert.equal((await invoke(args)).code, 1, 'refuses to replace existing config');
  });
});

test('rejects missing and overclaimed models', async () => {
  await withRouter(async (router, dir) => {
    const base = ['--router-url', router, '--output', join(dir, 'osr.patch.yml')];
    let result = await invoke([...base, '--model', 'missing']);
    assert.equal(result.code, 1);
    assert.match(result.stderr, /not advertised/);
    result = await invoke([...base, '--model', 'code-model', '--context-window', '131072']);
    assert.equal(result.code, 1);
    assert.match(result.stderr, /reports less/);
    result = await invoke([...base, '--model', 'chat-only']);
    assert.equal(result.code, 1);
    assert.match(result.stderr, /without tool support/);
  });
});

const { subagentPool, overlay, parseArgs, withBlock, instructionsBlock, servedContext, modelList, modelsYaml } =
  await import('./configure.mjs');

test('the Web UI lists every tool-capable OSR model after the default', () => {
  const models = { data: [
    { id: 'auto', owned_by: 'router' }, { id: 'small', owned_by: 'router' },
    { id: 'claude-x', owned_by: 'anthropic' }, { id: 'big' }, { id: 'unknown-tools' },
    { id: 'no-tools' }, { id: 'mid' }, { id: 'big' }, { id: ' spaced' },
  ] };
  const inventory = { models: [
    { name: 'big', tools: true, served_context_length: 131072 },
    { name: 'unknown-tools', tools: null, context_length: 262144 },  // not known to lack tools
    { name: 'no-tools', tools: false, served_context_length: 131072 },
    { name: 'mid', tools: true, served_context_length: 20480 },
    { name: 'embed', is_embedding: true },
  ] };
  const options = { model: 'big', contextWindow: 131072, maxTokens: 8192 };
  let { list, skipped } = modelList(models, inventory, options);
  assert.deepEqual(list, [
    { id: 'big', contextWindow: 131072, maxTokens: 8192 },          // the default, as given
    { id: 'auto', contextWindow: 20480, maxTokens: 8192 },          // an alias: the smallest usable window
    { id: 'small', contextWindow: 20480, maxTokens: 8192 },
    { id: 'claude-x', contextWindow: 65536, maxTokens: 8192 },      // not discovered: assumed
    { id: 'unknown-tools', contextWindow: 65536, maxTokens: 8192 }, // a limit only
    { id: 'mid', contextWindow: 20480, maxTokens: 8192 },
  ]);
  assert.deepEqual(skipped, []);
  // Honcho needs 32768: smaller models, and aliases that may route to them, drop out.
  ({ list, skipped } = modelList(models, inventory, { ...options, honchoMcpUrl: 'http://h:3000/mcp' }));
  assert.deepEqual(list.map(model => model.id), ['big', 'claude-x', 'unknown-tools']);
  assert.deepEqual(skipped, ['auto', 'small', 'mid']);
  // A model too small for DeepSeek at all is named, not listed, and so are the
  // aliases, as DSH_MODEL=auto would be refused there.
  models.data.push({ id: 'tiny' });
  inventory.models.push({ name: 'tiny', tools: true, served_context_length: 8192 });
  ({ list, skipped } = modelList(models, inventory, options));
  assert.deepEqual(list.map(model => model.id), ['big', 'claude-x', 'unknown-tools', 'mid']);
  assert.deepEqual(skipped, ['auto', 'small', 'tiny']);
  // Replies are capped at half a listed model's window.
  ({ list } = modelList(models, inventory, { ...options, maxTokens: 16384 }));
  assert.equal(list.find(model => model.id === 'mid').maxTokens, 10240);
  // The overlay writes exactly modelsYaml's text.
  const yaml = overlay({ ...options, routerUrl: 'http://r:1', apiKeyEnv: 'OSR_API_KEY', models: list });
  assert.ok(yaml.includes(`        models:\n${modelsYaml(list)}- id: agent-default-model\n`));
});

test('--print-models prints the list the overlay would hold', async () => {
  await withRouter(async router => {
    const result = await invoke(['--router-url', router, '--model', 'auto', '--context-window', 'auto', '--print-models']);
    assert.equal(result.code, 0, result.stderr);
    assert.equal(result.stdout, modelsYaml([
      { id: 'auto', contextWindow: 65536, maxTokens: 8192 },
      { id: 'code-model', contextWindow: 65536, maxTokens: 8192 },
    ]));
  });
  assert.throws(() => parseArgs(['--router-url', 'http://r:1', '--model', 'm', '--print-models', '--print-context']), /not both/);
});

test('auto: the window the model is served with, from the inventory', () => {
  const inventory = { models: [
    { name: 'lm', tools: true, context_length: 262144, served_context_length: 262144 },
    { name: 'strata', tools: true, context_length: 131072, served_context_length: 131072 },
    { name: 'ollama', tools: true, context_length: 262144 },         // a limit only
    { name: 'small', tools: true, context_length: 40960 },
    { name: 'no-tools', tools: false, served_context_length: 2048 },
    { name: 'embed', is_embedding: true, served_context_length: 512 },
  ] };
  assert.equal(servedContext(inventory, 'lm', true), 262144);
  assert.equal(servedContext(inventory, 'strata', true), 131072);
  assert.equal(servedContext(inventory, 'ollama', true), 65536);
  assert.equal(servedContext(inventory, 'small', true), 40960);
  // An alias may route a tool request to any tool-capable chat model.
  assert.equal(servedContext(inventory, 'auto', false), 40960);
  // Two servers of one model: the one that serves less.
  inventory.models.push({ name: 'lm', tools: true, served_context_length: 98304 });
  assert.equal(servedContext(inventory, 'lm', true), 98304);
  assert.equal(servedContext({ models: [] }, 'auto', false), 65536);
});

test('auto is resolved with --print-context; the overlay takes a number', () => {
  const base = ['--router-url', 'http://r:1', '--model', 'm'];
  assert.equal(parseArgs([...base, '--context-window', 'auto', '--print-context']).contextWindow, 'auto');
  assert.throws(() => parseArgs([...base, '--output', 'x', '--context-window', 'auto']), /--print-context/);
  assert.throws(() => parseArgs([...base, '--output', 'x', '--context-window', 'big']), /or auto/);
  assert.throws(() => parseArgs(base), /--output/);
});

test('Honcho adds one MCP entry whose key comes from the environment', () => {
  const options = parseArgs(['--router-url', 'http://192.0.2.50:8000', '--model', 'code-model', '--output', 'x',
    '--honcho-mcp-url', 'http://192.0.2.85:3000/mcp']);
  const yaml = overlay(options);
  assert.match(yaml, /- insert:\n {4}- id: memory-honcho\n {6}name: '@deepseek-ai\/dsh-mcp-client'/);
  assert.match(yaml, /transport: streamable-http/);
  assert.match(yaml, /url: "http:\/\/192\.0\.2\.85:3000\/mcp"/);
  assert.match(yaml, /Authorization: !!js '`Bearer \$\{process\.env\.HONCHO_API_KEY\}`'/);
  assert.match(yaml, /X-Honcho-Workspace-ID: "osr"/);
  assert.doesNotMatch(yaml, /expandTemplates|credential:/, 'the overlay stays readable by dsh 0.2.1, which sends ${credential:...} literally');
  assert.doesNotMatch(overlay(parseArgs(['--router-url', 'http://192.0.2.50:8000', '--model', 'm', '--output', 'x'])), /honcho/);
  assert.throws(() => parseArgs(['--router-url', 'http://r:1', '--model', 'm', '--output', 'x', '--honcho-mcp-url', 'http://h:3000/mcp?k=1']), /query/);
  assert.throws(() => parseArgs(['--router-url', 'http://r:1', '--model', 'm', '--output', 'x', '--honcho-peer', 'bad peer']), /honchoPeer/);
});

test('the managed AGENTS.md block is replaced or removed, the rest kept', () => {
  const options = parseArgs(['--router-url', 'http://r:1', '--model', 'm', '--output', 'x']);
  const block = instructionsBlock(options);
  assert.match(block, /peer `user`; you are peer `deepseek-harness`/);
  const mine = '# Mine\n\nKeep it short.\n';
  const once = withBlock(mine, block);
  assert.ok(once.startsWith(mine.trimEnd()));
  assert.equal(withBlock(once, block), once, 'idempotent');
  assert.equal(withBlock(once, ''), mine);
  assert.equal(withBlock('', block), block);
  assert.equal(withBlock(block, ''), '');
});

test('a block written before the rename from Ollama Smart Router is replaced, not doubled', () => {
  const options = parseArgs(['--router-url', 'http://r:1', '--model', 'm', '--output', 'x']);
  const block = instructionsBlock(options);
  const mine = '# Mine\n\nKeep it short.\n';
  const old = `${mine}\n<!-- osr-honcho:begin (managed by Ollama Smart Router; edits inside are replaced) -->\nold text\n<!-- osr-honcho:end -->\n`;
  const updated = withBlock(old, block);
  assert.equal(updated, withBlock(mine, block));
  assert.ok(!updated.includes('Ollama Smart Router'));
  assert.equal(updated.split('osr-honcho:begin').length, 2, 'exactly one block');
  assert.equal(withBlock(old, ''), mine);
});

test('Honcho initialize requires a JSON-RPC success, including over SSE', async () => {
  let payload = { jsonrpc: '2.0', id: 1, error: { code: -32602, message: 'workspace unavailable' } };
  let eventStream = false;
  await withRouter(async (router, dir) => {
    const args = ['--router-url', router, '--model', 'code-model', '--output', join(dir, 'honcho.yml'),
      '--honcho-mcp-url', `${router}/mcp`, '--force'];
    const env = { HONCHO_API_KEY: 'test-secret' };
    let result = await invoke(args, env);
    assert.equal(result.code, 1, 'HTTP 200 with a JSON-RPC error must fail');
    assert.match(result.stderr, /workspace unavailable/);
    payload = { jsonrpc: '2.0', id: 1, result: {} };
    result = await invoke(args, env);
    assert.equal(result.code, 1, 'a result without a protocol is not initialized');
    assert.match(result.stderr, /no negotiated protocol/);
    payload = { jsonrpc: '2.0', id: 1, result: { protocolVersion: '2025-06-18' } };
    result = await invoke(args, env);
    assert.equal(result.code, 0, result.stderr);
    payload = { jsonrpc: '2.0', id: null, error: { code: -32600, message: 'missing workspace header' } };
    result = await invoke(args, env);
    assert.equal(result.code, 1, 'an error with id null must fail');
    assert.match(result.stderr, /missing workspace header/);
    payload = { jsonrpc: '2.0', id: 7, result: { protocolVersion: '2025-06-18' } };
    result = await invoke(args, env);
    assert.equal(result.code, 1, 'a response to another request is not ours');
    assert.match(result.stderr, /unexpected JSON-RPC response/);
    eventStream = true;
    payload = { jsonrpc: '2.0', id: null, error: { code: -32600, message: 'missing workspace header' } };
    result = await invoke(args, env);
    assert.equal(result.code, 1, 'an SSE error with id null must fail');
    assert.match(result.stderr, /missing workspace header/);
    payload = { jsonrpc: '2.0', id: 1, error: { code: -32602, message: 'workspace unavailable' } };
    result = await invoke(args, env);
    assert.equal(result.code, 1, 'an SSE JSON-RPC error must fail');
    assert.match(result.stderr, /workspace unavailable/);
    payload = { jsonrpc: '2.0', id: 1, result: { protocolVersion: '2025-06-18' } };
    result = await invoke(args, env);
    assert.equal(result.code, 0, `SSE initialize failed: ${result.stderr}`);
  }, (_request, response) => {
    if (eventStream) {
      response.setHeader('Content-Type', 'text/event-stream');
      response.end(`event: message\ndata: ${JSON.stringify(payload)}\n\n`);
    } else {
      response.end(JSON.stringify(payload));
    }
  });
});

test('the Honcho workspace is the one the gateway names for the key', async () => {
  const own = { client: 'deepseek-harness-281', user: null, workspace: 'deepseek-harness-281', per_user: false };
  let whoami = { status: 200, body: own };
  const seen = [];
  await withRouter(async (router, dir) => {
    const output = join(dir, 'honcho.yml');
    const instructions = join(dir, 'AGENTS.md');
    const args = ['--router-url', router, '--model', 'code-model', '--output', output,
      '--honcho-mcp-url', `${router}/mcp`, '--instructions', instructions, '--force'];
    const env = { HONCHO_API_KEY: 'test-secret' };
    let result = await invoke(args, env);
    assert.equal(result.code, 0, result.stderr);
    assert.match(await readFile(output, 'utf8'), /X-Honcho-Workspace-ID: "deepseek-harness-281"/);
    assert.match(await readFile(instructions, 'utf8'), /Workspace: `deepseek-harness-281`/);
    assert.deepEqual(seen, ['deepseek-harness-281'], 'the key is checked against that workspace');
    whoami = { status: 200, body: { client: 'openwebui', user: null, workspace: null, per_user: true } };
    result = await invoke(args, env);
    assert.equal(result.code, 1, "Open WebUI's per-user key is not an agent's");
    assert.match(result.stderr, /Open WebUI's key/);
    whoami = { status: 404, body: { detail: 'Not Found' } };
    result = await invoke(args, env);
    assert.equal(result.code, 0, result.stderr);
    assert.match(await readFile(output, 'utf8'), /X-Honcho-Workspace-ID: "osr"/, 'a Honcho without the gateway keeps osr');
    whoami = { status: 200, body: own };
    result = await invoke([...args, '--honcho-workspace', 'lab'], env);
    assert.equal(result.code, 0, result.stderr);
    assert.match(await readFile(output, 'utf8'), /X-Honcho-Workspace-ID: "lab"/, 'a given workspace wins');
  }, (request, response) => {
    seen.push(request.headers['x-honcho-workspace-id']);
    response.end(JSON.stringify({ jsonrpc: '2.0', id: 1, result: { protocolVersion: '2025-06-18' } }));
  }, (_request, response) => {
    response.writeHead(whoami.status, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify(whoami.body));
  });
});

test('Open Terminal adds its own MCP entry, keyed from the environment', () => {
  const base = ['--router-url', 'http://192.0.2.50:8000', '--model', 'm', '--output', 'x'];
  const yaml = overlay(parseArgs([...base, '--open-terminal-url', 'http://192.0.2.70:8000/']));
  assert.match(yaml, /id: tools-open-terminal/);
  assert.match(yaml, /serverName: open_terminal/);
  assert.match(yaml, /url: "http:\/\/192\.0\.2\.70:8000\/mcp"/);
  assert.match(yaml, /Authorization: !!js '`Bearer \$\{process\.env\.OSR_OPEN_TERMINAL_KEY\}`'/);
  assert.doesNotMatch(overlay(parseArgs(base)), /open_terminal/);
  const both = overlay(parseArgs([...base, '--open-terminal-url', 'http://192.0.2.70:8000',
    '--honcho-mcp-url', 'http://192.0.2.85:3000/mcp']));
  assert.equal(both.match(/- insert:/g).length, 2, 'Honcho and Open Terminal are separate entries');
  assert.throws(() => parseArgs([...base, '--open-terminal-url', 'http://192.0.2.70:8000/mcp']), /without a path/);
  assert.throws(() => parseArgs([...base, '--open-terminal-key-env', 'bad name']), /openTerminalKeyEnv/);
});

test('Open Terminal initialize must succeed with this CT key before the overlay is written', async () => {
  let payload = { jsonrpc: '2.0', id: 1, result: { protocolVersion: '2025-03-26' } };
  let seen;
  await withRouter(async (router, dir) => {
    const output = join(dir, 'ot.yml');
    const args = ['--router-url', router, '--model', 'code-model', '--output', output,
      '--open-terminal-url', router, '--force'];
    let result = await invoke(args, { OSR_OPEN_TERMINAL_KEY: 'test-secret' });
    assert.equal(result.code, 0, result.stderr);
    assert.equal(JSON.parse(seen).method, 'initialize');
    assert.doesNotMatch(await readFile(output, 'utf8'), /test-secret/);
    result = await invoke(args, { OSR_OPEN_TERMINAL_KEY: 'wrong-key' });
    assert.equal(result.code, 1);
    assert.match(result.stderr, /rejected this CT's key/);
    payload = { jsonrpc: '2.0', id: 1, error: { code: -32603, message: 'spawner down' } };
    result = await invoke(args, { OSR_OPEN_TERMINAL_KEY: 'test-secret' });
    assert.equal(result.code, 1);
    assert.match(result.stderr, /spawner down/);
    result = await invoke(args);
    assert.equal(result.code, 1);
    assert.match(result.stderr, /Set OSR_OPEN_TERMINAL_KEY/);
  }, (request, response) => {
    let body = '';
    request.on('data', chunk => { body += chunk; });
    request.on('end', () => { seen = body; response.end(JSON.stringify(payload)); });
  });
});

test('sub-tasks: the subagent alias comes from the inventory and is the default route', () => {
  const entry = (name, server, window) => ({ name, server, tools: true, served_context_length: window });
  const inventory = {
    models: [entry('big', 'http://a', 131072), entry('mid', 'http://b', 65536), entry('tiny', 'http://c', 4096)],
    slots: { 'http://a': 2 }, subagents: { enabled: true, models: ['big', 'mid'] },
  };
  assert.deepEqual(subagentPool(inventory), { window: 65536, limit: 3 });
  const options = parseArgs(['--router-url', 'http://r:1', '--model', 'auto', '--context-window', '65536', '--output', 'x']);
  const models = { data: [{ id: 'auto', owned_by: 'router' }, { id: 'big' }] };
  const { list } = modelList(models, inventory, options);
  assert.deepEqual(list.map(model => model.id), ['auto', 'subagent', 'big']);
  assert.equal(list[1].contextWindow, 65536);
  for (const older of [{ models: inventory.models }, { ...inventory, subagents: { enabled: false, models: [] } }]) {
    assert.equal(subagentPool(older), null);
    assert.ok(!modelList(models, older, options).list.some(model => model.id === 'subagent'));
  }
  const yaml = overlay({ ...options, models: list, subagentRoute: 'subagent', subagentLimit: 3 });
  assert.match(yaml, /- id: subagent-model-selection-settings\n  config:\n    defaultModel:\n      provider: osr\n      model: "subagent"\n/);
  assert.match(yaml, /- id: subagent\n  config:\n    maxActiveSubagents: 3\n/);
  assert.doesNotMatch(overlay({ ...options, models: list }), /defaultModel|maxActiveSubagents/);
  assert.throws(() => parseArgs(['--router-url', 'http://r:1', '--model', 'm', '--output', 'x', '--subagent-model', 'a b']), /Invalid subagent/);
});
