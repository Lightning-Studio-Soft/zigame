// Drives the REAL Gemini CLI through whole turns with no Google account and no
// model call: a scripted stand-in for the Gemini API (`streamGenerateContent`
// over SSE on 127.0.0.1, reached through GOOGLE_GEMINI_BASE_URL) plus a
// stand-in MCP server named `zigame`, under a scratch HOME so nothing of the
// person's ~/.gemini is read or written. What the "model" says is scripted;
// every line Gemini prints is Gemini's. This is how
// the captures in src/agent/fixtures/gemini_* were made, and how they are
// re-made after a Gemini CLI bump.
//
// The CLI sends usage statistics to Google unless its settings say no. The
// scratch settings say no, and on Linux run it with no network at all:
//
//   unshare -rn sh -c 'ip link set lo up; node tools/agent/gemini_fake_model.mjs <scenario> --gemini <bundle/gemini.js>'
//
//   node tools/agent/gemini_fake_model.mjs <scenario> [options]
//
// Scenarios:
//   plain       one reply, in two pieces, after a thought
//   allowed     the model calls `spawn` (a tool the adapter pre-approves)
//   destroy     the model calls `destroy`, which asks
//   shell       the model runs a shell command, which asks
//   edit        the model writes a file, which asks with a diff
//   read        the model reads a file inside the project (no ask)
//   agent       the model starts Gemini's own subagent, which runs a command
//   call        the model calls `--tool NAME` with `--args JSON` (@PROJECT is its folder)
//   slow        a reply that never ends, cancelled after a second
//   ratelimit   the API answers 429
//   noauth      no key and no base URL: what a missing sign-in says
//   serve       only run the stand-in model (and MCP server) and print their URLs, for
//               `zig build agent-probe -- approve --provider gemini --fake-model <url>`;
//               `--script <scenario>` picks what the model answers
//
// Options:
//   --out DIR          where the capture goes (default zig-out/gemini-fake/<scenario>)
//   --gemini FILE      the CLI's bundle/gemini.js, or an executable (default: gemini on PATH)
//   --reply ID         the option id a permission request is answered with
//                      (default proceed_once; `cancelled` answers with that outcome)
//   --tool NAME, --args JSON   the call of the `call` scenario
//   --auth TYPE        the sign-in the scratch settings name (oauth-personal, gemini-api-key)
//   --mode MODE        session/set_mode before the prompt (default, plan, yolo…)
//   --load             after the turn, a second process loads the session and takes a turn
//   --env NAME=VALUE   one more variable for the CLI (repeatable)
//   --arg ARG          one more argument for the CLI (repeatable)
//
// Output in --out: stdout.jsonl (the capture), stdin.jsonl (what was sent),
// stderr.txt, requests.log, model-request-<n>.json, mcp-calls.jsonl, project/,
// and fixture.jsonl: the last process's stdout with the folder's path replaced by
// /work/project and the long list of slash commands left out (src/agent/fixtures/).
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { spawn } from 'node:child_process';

const args = process.argv.slice(2);
const scenarioName = args[0] ?? '';
const option = (name, fallback) => {
  const index = args.indexOf(`--${name}`);
  return index >= 0 ? args[index + 1] : fallback;
};
const options = (name) => args.flatMap((arg, index) => (arg === `--${name}` ? [args[index + 1]] : []));
const outDir = path.resolve(option('out', path.join('zig-out', 'gemini-fake', scenarioName)));
const geminiExe = option('gemini', 'gemini');

// ─── the scripted model ────────────────────────────────────────────────────
const text = (value) => ({ text: value });
const call = (name, callArgs) => ({ functionCall: { name, args: callArgs } });
const thenDone = (parts) => (index) => (index === 0 ? [parts] : [[text('done')]]);
const project = path.join(outDir, 'project');
const scenarios = {
  plain: () => [[{ text: '**Looking at the scene**\n\nI will check the camera first.', thought: true }], [text('Hello, ')], [text('world.')]],
  allowed: thenDone([call('mcp_zigame_spawn', { name: 'Cube', position: [0, 1, 2] })]),
  destroy: thenDone([call('mcp_zigame_destroy', { entity: 1 })]),
  shell: thenDone([call('run_shell_command', { command: 'mkdir made-by-gemini', description: 'Make a folder' })]),
  edit: thenDone([call('write_file', { file_path: path.join(project, 'notes.txt'), content: 'one\ntwo\n' })]),
  read: thenDone([call('read_file', { file_path: path.join(project, 'readme.txt') })]),
  agent: thenDone([call('invoke_agent', { agent_name: 'generalist', prompt: 'Run mkdir made-by-subagent' })]),
  call: (index) => thenDone([call(option('tool', 'read_file'), JSON.parse(option('args', '{}').replaceAll('@PROJECT', project)))])(index),
  slow: () => 'slow',
  ratelimit: () => 429,
  noauth: () => [[text('never asked')]],
  serve: (index) => (scenarios[option('script', 'plain')] ?? scenarios.plain)(index),
};
const script = scenarios[scenarioName];
if (!script) {
  console.error(`usage: node tools/agent/gemini_fake_model.mjs <${Object.keys(scenarios).join('|')}> [options]`);
  process.exit(2);
}

fs.mkdirSync(outDir, { recursive: true });
const home = path.join(outDir, 'home');
fs.mkdirSync(path.join(home, '.gemini'), { recursive: true });
fs.mkdirSync(project, { recursive: true });
fs.writeFileSync(path.join(project, 'readme.txt'), 'A scratch project.\n');
const authType = option('auth', '');
fs.writeFileSync(path.join(home, '.gemini', 'settings.json'), JSON.stringify({ privacy: { usageStatisticsEnabled: false }, general: { enableAutoUpdate: false, enableAutoUpdateNotification: false }, ...(authType ? { security: { auth: { selectedType: authType } } } : {}) }, null, 2));
const logFile = path.join(outDir, 'requests.log');
fs.writeFileSync(logFile, '');
for (const name of fs.readdirSync(outDir)) if (name.startsWith('model-request-') || name === 'mcp-calls.jsonl') fs.rmSync(path.join(outDir, name));
const log = (line) => fs.appendFileSync(logFile, line + '\n');

let modelRequests = 0;
const modelServer = http.createServer((req, res) => {
  let body = '';
  req.on('data', (chunk) => (body += chunk));
  req.on('end', () => {
    log(`MODEL ${req.method} ${req.url} ${body.length} bytes`);
    const usage = { promptTokenCount: 120, candidatesTokenCount: 8, cachedContentTokenCount: 100, thoughtsTokenCount: 3, totalTokenCount: 131 };
    if (req.url.includes(':countTokens')) {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end('{"totalTokens":120}');
      return;
    }
    if (!req.url.includes(':streamGenerateContent')) {
      // A one-shot question of the CLI's own (a session title, a routing
      // choice): answered with nothing useful, which it lives without.
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ candidates: [{ content: { role: 'model', parts: [{ text: '{}' }] }, finishReason: 'STOP', index: 0 }], usageMetadata: usage }));
      return;
    }
    const index = modelRequests++;
    fs.writeFileSync(path.join(outDir, `model-request-${index}.json`), body);
    const chunks = script(index);
    if (chunks === 429) {
      res.writeHead(429, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { code: 429, status: 'RESOURCE_EXHAUSTED', message: 'You exceeded your current quota.' } }));
      return;
    }
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    const send = (parts, last) =>
      res.write(`data: ${JSON.stringify({ candidates: [{ content: { role: 'model', parts }, index: 0, ...(last ? { finishReason: 'STOP' } : {}) }], ...(last ? { usageMetadata: usage } : {}), modelVersion: 'fake-model', responseId: `resp-${index}` })}\r\n\r\n`);
    if (chunks === 'slow') {
      send([text('Counting: ')], false);
      const timer = setInterval(() => send([text('tick ')], false), 200);
      res.on('close', () => clearInterval(timer));
      return;
    }
    chunks.forEach((parts, position) => send(parts, position === chunks.length - 1));
    res.end();
  });
});

// ─── the stand-in engine (streamable HTTP, one JSON object per answer) ──────
const entity = { type: 'object', properties: { entity: { type: 'integer' } }, required: ['entity'] };
const tools = [
  { name: 'spawn', description: 'Create an entity', inputSchema: { type: 'object', properties: { name: { type: 'string' }, position: { type: 'array', items: { type: 'number' } } } } },
  { name: 'destroy', description: 'Delete an entity', inputSchema: entity },
  { name: 'approve', description: 'The permission prompt', inputSchema: { type: 'object', properties: {} } },
];
const mcpServer = http.createServer((req, res) => {
  let body = '';
  req.on('data', (chunk) => (body += chunk));
  req.on('end', () => {
    if (req.method !== 'POST') {
      log(`MCP ${req.method} ${req.url}`);
      res.writeHead(405).end();
      return;
    }
    const message = JSON.parse(body);
    log(`MCP ${message.method}`);
    if (message.id === undefined) {
      res.writeHead(202).end();
      return;
    }
    let result = {};
    if (message.method === 'initialize') result = { protocolVersion: message.params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: 'zigame', version: '0' }, instructions: 'A stand-in engine.' };
    if (message.method === 'tools/list') result = { tools };
    if (message.method === 'tools/call') {
      fs.appendFileSync(path.join(outDir, 'mcp-calls.jsonl'), JSON.stringify(message.params) + '\n');
      result = { content: [{ type: 'text', text: `${message.params.name} ran` }] };
    }
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ jsonrpc: '2.0', id: message.id, result }));
  });
});

const listen = (server) => new Promise((resolve) => server.listen(0, '127.0.0.1', () => resolve(server.address().port)));
const modelUrl = `http://127.0.0.1:${await listen(modelServer)}`;
const mcpUrl = `http://127.0.0.1:${await listen(mcpServer)}/mcp`;
const version = { name: 'zigame', title: 'zigame editor', version: '1' };

// Only what the CLI needs: never the person's keys, never their home.
const env = {
  PATH: process.env.PATH,
  HOME: home,
  USERPROFILE: home,
  XDG_CONFIG_HOME: path.join(home, '.config'),
  XDG_CACHE_HOME: path.join(home, '.cache'),
  XDG_DATA_HOME: path.join(home, '.local', 'share'),
  GEMINI_CLI_NO_RELAUNCH: 'true',
  NO_BROWSER: 'true',
  ...(scenarioName === 'noauth' ? {} : { GOOGLE_GEMINI_BASE_URL: modelUrl, GEMINI_API_KEY: 'not-a-key' }),
  ...Object.fromEntries(options('env').map((pair) => [pair.slice(0, pair.indexOf('=')), pair.slice(pair.indexOf('=') + 1)])),
};

if (scenarioName === 'serve') {
  console.log(JSON.stringify({ model_url: modelUrl, mcp_url: mcpUrl, home, project }));
} else {
  const stdoutFile = path.join(outDir, 'stdout.jsonl');
  const stdinFile = path.join(outDir, 'stdin.jsonl');
  for (const file of [stdoutFile, stdinFile, path.join(outDir, 'stderr.txt')]) fs.writeFileSync(file, '');
  let lastStart = 0;
  const first = await runSession(null);
  if (args.includes('--load') && first) await runSession(first);
  const lastRun = fs.readFileSync(stdoutFile, 'utf8').slice(lastStart).split('\n').filter((line) => line && !line.includes('available_commands_update'));
  fs.writeFileSync(path.join(outDir, 'fixture.jsonl'), lastRun.map((line) => line.replaceAll(project, '/work/project').replaceAll(home, '/work/home') + '\n').join(''));
  modelServer.closeAllConnections();
  mcpServer.closeAllConnections();
  modelServer.close();
  mcpServer.close();

  // One process: initialize, a session (new or loaded), a prompt, then stdin closes.
  async function runSession(loadId) {
    lastStart = fs.statSync(stdoutFile).size;
    const cliArgs = ['--acp', '--approval-mode', 'default', '--skip-trust', '-m', 'gemini-2.5-flash', ...options('arg')];
    const viaNode = geminiExe.endsWith('.js');
    const child = spawn(viaNode ? process.execPath : geminiExe, viaNode ? [geminiExe, ...cliArgs] : cliArgs, { cwd: project, env, stdio: ['pipe', 'pipe', 'pipe'] });
    child.stderr.on('data', (chunk) => fs.appendFileSync(path.join(outDir, 'stderr.txt'), chunk));
    const exited = new Promise((resolve) => child.on('close', (code, signal) => resolve({ code, signal })));
    const waiting = new Map();
    let nextId = 1;
    const write = (message) => {
      const line = JSON.stringify({ jsonrpc: '2.0', ...message });
      fs.appendFileSync(stdinFile, line + '\n');
      child.stdin.write(line + '\n');
    };
    const request = (method, params) => {
      const id = nextId++;
      write({ id, method, params });
      return new Promise((resolve) => waiting.set(id, resolve));
    };
    readline.createInterface({ input: child.stdout }).on('line', (line) => {
      fs.appendFileSync(stdoutFile, line + '\n');
      let message;
      try {
        message = JSON.parse(line);
      } catch {
        return;
      }
      if (message.method === 'session/request_permission') {
        const reply = option('reply', 'proceed_once');
        write({ id: message.id, result: { outcome: reply === 'cancelled' ? { outcome: 'cancelled' } : { outcome: 'selected', optionId: reply } } });
      } else if (message.id !== undefined && message.method === undefined) {
        waiting.get(message.id)?.(message);
      }
    });
    const gone = exited.then(() => ({ error: { message: 'exited' } }));
    const ask = (method, params) => Promise.race([request(method, params), gone]);
    await ask('initialize', { protocolVersion: 1, clientInfo: version, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false } });
    const mcpServers = [{ type: 'http', name: 'zigame', url: mcpUrl, headers: [] }];
    const opened = loadId ? await ask('session/load', { sessionId: loadId, cwd: project, mcpServers }) : await ask('session/new', { cwd: project, mcpServers });
    const sessionId = loadId ?? opened.result?.sessionId;
    if (sessionId && !opened.error) {
      const mode = option('mode', null);
      if (mode) await ask('session/set_mode', { sessionId, modeId: mode });
      const prompt = ask('session/prompt', { sessionId, prompt: [{ type: 'text', text: loadId ? 'And again' : 'Go' }] });
      if (scenarioName === 'slow') setTimeout(() => write({ method: 'session/cancel', params: { sessionId } }), 1000);
      await prompt;
    }
    child.stdin.end();
    const killer = setTimeout(() => child.kill('SIGKILL'), 10_000);
    const exit = await exited;
    clearTimeout(killer);
    log(`EXIT ${JSON.stringify(exit)}`);
    return opened.error ? null : sessionId;
  }
}
