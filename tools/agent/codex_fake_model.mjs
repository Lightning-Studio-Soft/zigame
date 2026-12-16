// Drives the REAL Codex CLI through whole turns with no login and no model call:
// a scripted stand-in for the model (the OpenAI Responses API over SSE on
// 127.0.0.1) plus a stand-in MCP server named `zigame`, under a scratch
// CODEX_HOME so nothing of the person's ~/.codex is read or written. What the
// "model" says is scripted; every line Codex prints is Codex's. This is how
// the captures in src/agent/fixtures/codex_*
// were made, and how they are re-made after a Codex bump.
//
//   node tools/agent/codex_fake_model.mjs <scenario> [options]
//
// Scenarios:
//   plain       one reply ("ok"): shows the request Codex sends (tools, instructions)
//   plan        a reasoning summary, update_plan twice, then a streamed reply
//   mcp         the model calls the MUTATING tool `spawn` on the zigame server
//   escalate    the model runs `mkdir made-by-codex` asking to leave the sandbox
//   destroy     the model calls `destroy`, which the allowlist pre-approves (no card)
//   lua         the model calls `run_lua`: not pre-approved, so an approval card
//   fetch       the model calls `fetch_asset`, which needs the person (marked destructive)
//   serve       only run the stand-in model (and MCP server) and print their URLs,
//               for `zig build agent-probe -- approve --provider codex --fake-model
//               <url>` (run with CODEX_HOME=<the printed codex_home>); `--script
//               <scenario>` picks what the model answers
//
// Options:
//   --out DIR          where the capture goes (default zig-out/codex-fake/<scenario>)
//   --codex EXE        the codex executable (default: the desktop app's, newest)
//   --model SLUG       the model name Codex is told (default fake-model; a built-in
//                      slug such as gpt-5.5 makes Codex use that model's real tool set)
//   --allowlist        pre-approve `spawn` and `list_entities` per tool, as the adapter does
//   --approve-for-me   exec's only on-request mode (instead of --sandbox workspace-write)
//   --hook             the adapter's PermissionRequest hook (an mcp_tool hook calling
//                      `approve`), trusted through `codex app-server`'s hooks/list
//   --reply allow|deny what the stand-in `approve` tool answers (default allow)
//   --delay-ms N       how long `approve` waits before answering (a slow click)
//
// Output in --out: stdout.jsonl (the capture), stderr.txt, requests.log,
// model-request-<n>.json, mcp-calls.jsonl, argv.json, project/ (the cwd).
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { spawn } from 'node:child_process';

// ─── arguments ─────────────────────────────────────────────────────────────
const argv = process.argv.slice(2);
const scenarioName = argv[0];
const option = (name, fallback) => {
  const index = argv.indexOf(`--${name}`);
  return index > 0 && index + 1 < argv.length ? argv[index + 1] : fallback;
};
const flag = (name) => argv.includes(`--${name}`);
const outDir = path.resolve(option('out', path.join('zig-out', 'codex-fake', scenarioName ?? 'none')));
const reply = option('reply', 'allow');
const delayMs = Number(option('delay-ms', '0'));

/// The newest codex.exe the desktop app installed: under a build-hash folder of
/// `%LOCALAPPDATA%\OpenAI\Codex\bin`, or (since December 2026) in a version folder of
/// `~/.codex/packages/standalone/releases`, which the junctions on PATH lead to
/// (src/agent/discover.zig `findCodex` has the whole layout).
function defaultCodex() {
  const exe = process.platform === 'win32' ? 'codex.exe' : 'codex';
  const newest = (root, inner) => fs.existsSync(root)
    ? fs.readdirSync(root)
        .map((entry) => path.join(root, entry, ...inner, exe))
        .filter((file) => fs.existsSync(file))
        .sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs)
    : [];
  const found = [
    ...newest(path.join(process.env.LOCALAPPDATA ?? '', 'OpenAI', 'Codex', 'bin'), []),
    ...newest(path.join(os.homedir(), '.codex', 'packages', 'standalone', 'releases'), ['bin']),
  ];
  return found[0] ?? 'codex';
}
const codexExe = option('codex', defaultCodex());

// ─── the scripted model ────────────────────────────────────────────────────
const scenarios = {
  plain: () => [{ type: 'message', text: 'ok' }],
  plan: (index) => {
    if (index === 0) {
      return [
        { type: 'reasoning', summary: ['**Planning the change**\n\nI will look at the scene first, then add the cube and its spinner.'] },
        {
          type: 'function_call',
          call_id: 'call_plan_1',
          name: 'update_plan',
          arguments: {
            explanation: 'Two steps.',
            plan: [
              { step: 'Inspect the scene', status: 'in_progress' },
              { step: 'Add a cube with a Spinner', status: 'pending' },
            ],
          },
        },
      ];
    }
    if (index === 1) {
      return [
        { type: 'reasoning', summary: ['**Adding the cube**\n\nThe scene has a camera only.'] },
        {
          type: 'function_call',
          call_id: 'call_plan_2',
          name: 'update_plan',
          arguments: {
            plan: [
              { step: 'Inspect the scene', status: 'completed' },
              { step: 'Add a cube with a Spinner', status: 'completed' },
            ],
          },
        },
      ];
    }
    return [{ type: 'message', text: 'Added a spinning cube.', deltas: ['Added a ', 'spinning cube.'] }];
  },
  mcp: (index) =>
    index === 0
      ? [{ type: 'function_call', call_id: 'call_mcp_1', name: 'spawn', namespace: 'mcp__zigame', arguments: {} }]
      : [{ type: 'message', text: 'done' }],
  escalate: (index) =>
    index === 0
      ? [
          {
            type: 'function_call',
            call_id: 'call_exec_1',
            name: 'exec_command',
            arguments: { cmd: 'mkdir made-by-codex', sandbox_permissions: 'require_escalated', justification: 'Make a folder outside the sandbox?' },
          },
        ]
      : [{ type: 'message', text: 'done' }],
  // The model runs `destroy`, which the allowlist pre-approves (it is
  // undoable): it runs without a card.
  destroy: (index) =>
    index === 0
      ? [{ type: 'function_call', call_id: 'call_destroy_1', name: 'destroy', namespace: 'mcp__zigame', arguments: { entity: 1 } }]
      : [{ type: 'message', text: 'done' }],
  // The model runs Lua it wrote: not pre-approved and not marked destructive,
  // so it asks through the adapter's hook, an approval card (`serve --script lua`).
  lua: (index) =>
    index === 0
      ? [{ type: 'function_call', call_id: 'call_lua_1', name: 'run_lua', namespace: 'mcp__zigame', arguments: { code: 'return 1 + 1' } }]
      : [{ type: 'message', text: 'done' }],
  // The model downloads a file: a tool that needs the person (marked
  // destructive). Run it with the probe's --deny: nothing is fetched.
  fetch: (index) =>
    index === 0
      ? [{ type: 'function_call', call_id: 'call_fetch_1', name: 'fetch_asset', namespace: 'mcp__zigame', arguments: { url: 'https://example.invalid/a.png' } }]
      : [{ type: 'message', text: 'done' }],
  serve: (index) => (scenarios[option('script', 'plain')] ?? scenarios.plain)(index),
};
const script = scenarios[scenarioName];
if (!script) {
  console.error(`usage: node tools/agent/codex_fake_model.mjs <${Object.keys(scenarios).join('|')}> [options]`);
  process.exit(2);
}

fs.mkdirSync(outDir, { recursive: true });
const codexHome = path.join(outDir, 'codex-home');
const project = path.join(outDir, 'project');
fs.mkdirSync(codexHome, { recursive: true });
fs.mkdirSync(project, { recursive: true });
const logFile = path.join(outDir, 'requests.log');
fs.writeFileSync(logFile, '');
fs.rmSync(path.join(outDir, 'mcp-calls.jsonl'), { force: true });
const log = (line) => fs.appendFileSync(logFile, line + '\n');

let modelRequests = 0;
const modelServer = http.createServer((req, res) => {
  let body = '';
  req.on('data', (chunk) => (body += chunk));
  req.on('end', () => {
    log(`MODEL ${req.method} ${req.url} ${body.length} bytes`);
    if (req.method !== 'POST' || !req.url.includes('responses')) {
      res.writeHead(404, { 'content-type': 'application/json' });
      res.end('{"error":{"message":"not here"}}');
      return;
    }
    const index = modelRequests++;
    fs.writeFileSync(path.join(outDir, `model-request-${index}.json`), body);
    const outputs = script(index) ?? [{ type: 'message', text: 'done' }];
    res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' });
    const send = (type, data) => res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
    const responseId = `resp_${index}`;
    send('response.created', { response: { id: responseId } });
    outputs.forEach((output, position) => {
      const id = `${output.type}_${index}_${position}`;
      let item;
      if (output.type === 'message') {
        item = { type: 'message', role: 'assistant', id, content: [{ type: 'output_text', text: output.text }] };
        send('response.output_item.added', { output_index: position, item: { ...item, content: [] } });
        for (const piece of output.deltas ?? [output.text]) send('response.output_text.delta', { item_id: id, output_index: position, content_index: 0, delta: piece });
      } else if (output.type === 'reasoning') {
        item = { type: 'reasoning', id, summary: output.summary.map((text) => ({ type: 'summary_text', text })), content: null, encrypted_content: null };
        send('response.output_item.added', { output_index: position, item: { ...item, summary: [] } });
        output.summary.forEach((text, summaryIndex) => {
          send('response.reasoning_summary_part.added', { item_id: id, output_index: position, summary_index: summaryIndex, part: { type: 'summary_text', text: '' } });
          send('response.reasoning_summary_text.delta', { item_id: id, output_index: position, summary_index: summaryIndex, delta: text });
        });
      } else {
        item = { type: 'function_call', id, call_id: output.call_id, name: output.name, arguments: JSON.stringify(output.arguments) };
        if (output.namespace) item.namespace = output.namespace;
        send('response.output_item.added', { output_index: position, item });
      }
      send('response.output_item.done', { output_index: position, item });
    });
    send('response.completed', {
      response: {
        id: responseId,
        usage: { input_tokens: 100, input_tokens_details: { cached_tokens: 0 }, output_tokens: 10, output_tokens_details: { reasoning_tokens: 3 }, total_tokens: 110 },
      },
    });
    res.end();
  });
});

// ─── the stand-in MCP server (Streamable HTTP, JSON replies) ───────────────
// Annotated the way src/mcp/tools.zig annotates the engine's tools
// (readOnlyHint = !mutates): Codex 0.155 lets a read-only tool through under
// approval_policy="never" and asks about every other one.
const mcpTools = [
  { name: 'approve', description: 'Permission prompt tool.', inputSchema: { type: 'object', additionalProperties: true }, annotations: { readOnlyHint: false, destructiveHint: true } },
  { name: 'list_entities', description: 'List the entities.', inputSchema: { type: 'object', properties: {}, additionalProperties: false }, annotations: { readOnlyHint: true, destructiveHint: false } },
  { name: 'spawn', description: 'Spawn an entity.', inputSchema: { type: 'object', additionalProperties: true }, annotations: { readOnlyHint: false, destructiveHint: false } },
];
const decision = (behavior) =>
  JSON.stringify({
    hookSpecificOutput: {
      hookEventName: 'PermissionRequest',
      decision: behavior === 'allow' ? { behavior: 'allow' } : { behavior: 'deny', message: 'The person said no in the zigame editor.' },
    },
  });
const mcpServer = http.createServer((req, res) => {
  let body = '';
  req.on('data', (chunk) => (body += chunk));
  req.on('end', () => {
    log(`MCP ${req.method} ${req.url} ${body}`);
    let message;
    try {
      message = JSON.parse(body);
    } catch {
      res.writeHead(req.method === 'POST' ? 400 : 405);
      res.end();
      return;
    }
    if (message.id === undefined) {
      res.writeHead(202);
      res.end();
      return;
    }
    const answer = (result) => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ jsonrpc: '2.0', id: message.id, result }));
    };
    if (message.method === 'initialize') {
      answer({ protocolVersion: message.params?.protocolVersion ?? '2025-06-18', capabilities: { tools: { listChanged: false } }, serverInfo: { name: 'zigame', version: 'fake' } });
    } else if (message.method === 'tools/list') {
      answer({ tools: mcpTools });
    } else if (message.method === 'tools/call') {
      fs.appendFileSync(path.join(outDir, 'mcp-calls.jsonl'), JSON.stringify(message.params) + '\n');
      if (message.params?.name === 'approve') {
        const text = decision(reply);
        setTimeout(() => {
          log(`APPROVE after ${delayMs} ms -> ${text}`);
          answer({ content: [{ type: 'text', text }] });
        }, delayMs);
      } else {
        answer({ content: [{ type: 'text', text: '[{"id":1,"name":"Main Camera","components":["Transform","Camera"]}]' }] });
      }
    } else {
      answer({});
    }
  });
});

await new Promise((resolve) => modelServer.listen(0, '127.0.0.1', resolve));
await new Promise((resolve) => mcpServer.listen(0, '127.0.0.1', resolve));
const modelUrl = `http://127.0.0.1:${modelServer.address().port}/v1`;
const mcpUrl = `http://127.0.0.1:${mcpServer.address().port}/mcp`;

/// The `-c` overrides that point Codex at the stand-in model.
const providerArgs = [
  'model_provider="zfake"',
  'model_providers.zfake.name="zfake"',
  `model_providers.zfake.base_url="${modelUrl}"`,
  'model_providers.zfake.wire_api="responses"',
  'model_providers.zfake.experimental_bearer_token="fake"',
  'model_providers.zfake.supports_websockets=false',
  'model_providers.zfake.request_max_retries=0',
  'model_providers.zfake.stream_max_retries=0',
  // Nothing that reaches for the network or an account.
  'features.plugins=false',
  'features.apps=false',
  'features.goals=false',
  'features.multi_agent=false',
  'tools.update_plan.enabled=true',
].flatMap((entry) => ['-c', entry]);

// ─── the adapter's PermissionRequest hook (src/agent/codex_hook.zig) ──────
const hookConfig =
  'hooks.PermissionRequest=[{hooks = [{type = "mcp_tool", server = "zigame", tool = "approve", timeout = 660, ' +
  'input = { tool_name = "${tool_name}", input = "${tool_input}", tool_use_id = "${turn_id}", hook_event_name = "${hook_event_name}" }}]}]';

/// Codex runs a session hook only once it is trusted; its hash is Codex's own.
/// Ask `codex app-server` (JSON-RPC on stdio, no model call) for it.
async function hookTrust() {
  const child = spawn(codexExe, ['app-server', '-c', hookConfig], { env: { ...process.env, CODEX_HOME: codexHome }, stdio: ['pipe', 'pipe', 'ignore'] });
  const lines = readline.createInterface({ input: child.stdout });
  const found = await new Promise((resolve) => {
    const timer = setTimeout(() => resolve(null), 20000);
    lines.on('line', (line) => {
      const message = JSON.parse(line);
      if (message.id !== 2) return;
      clearTimeout(timer);
      for (const entry of message.result?.data ?? []) {
        for (const hook of entry.hooks ?? []) {
          if (hook.source === 'sessionFlags' && hook.eventName === 'permissionRequest' && hook.handlerType === 'mcpTool') resolve(hook);
        }
      }
      resolve(null);
    });
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { clientInfo: { name: 'zigame', title: 'zigame', version: '0.0.1' } } }) + '\n');
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'initialized' }) + '\n');
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'hooks/list', params: { cwds: [project] } }) + '\n');
  });
  child.kill();
  if (!found) throw new Error('hooks/list did not list the PermissionRequest hook');
  log(`TRUST ${found.key} ${found.currentHash} (${found.trustStatus})`);
  const quoted = (text) => JSON.stringify(text); // a TOML basic string is a JSON string here
  return `hooks.state={ ${quoted(found.key)} = { trusted_hash = ${quoted(found.currentHash)} } }`;
}

async function runCodex() {
  const extra = [];
  if (flag('allowlist')) extra.push('-c', 'mcp_servers.zigame.tools={spawn = {approval_mode = "approve"}, list_entities = {approval_mode = "approve"}}');
  if (flag('hook')) extra.push('-c', hookConfig, '-c', await hookTrust());
  const args = [
    'exec', '--json', '--color', 'never', '--skip-git-repo-check',
    ...(flag('approve-for-me') ? ['--approve-for-me'] : ['--sandbox', 'workspace-write', '-c', 'approval_policy="never"']),
    '-c', `mcp_servers.zigame.url="${mcpUrl}"`,
    ...providerArgs,
    ...extra,
    '-m', option('model', 'fake-model'),
    '-C', project,
    '-',
  ];
  fs.writeFileSync(path.join(outDir, 'argv.json'), JSON.stringify([codexExe, ...args], null, 1));
  const child = spawn(codexExe, args, { cwd: project, env: { ...process.env, CODEX_HOME: codexHome }, stdio: ['pipe', 'pipe', 'pipe'] });
  child.stdout.pipe(fs.createWriteStream(path.join(outDir, 'stdout.jsonl')));
  child.stderr.pipe(fs.createWriteStream(path.join(outDir, 'stderr.txt')));
  child.stdin.end(`Run the ${scenarioName} scenario.\n`);
  const timer = setTimeout(() => {
    log('TIMEOUT: killing codex');
    child.kill();
  }, 120000 + delayMs);
  const code = await new Promise((resolve) => child.on('exit', resolve));
  clearTimeout(timer);
  log(`EXIT ${code}`);
  console.log(`codex exited ${code}; model requests ${modelRequests}; capture in ${path.join(outDir, 'stdout.jsonl')}`);
  modelServer.close();
  mcpServer.close();
}

if (scenarioName === 'serve') {
  console.log(JSON.stringify({ model_url: modelUrl, mcp_url: mcpUrl, codex_home: codexHome, provider_args: providerArgs }));
  console.log('serving; Ctrl+C to stop');
} else {
  await runCodex();
}
