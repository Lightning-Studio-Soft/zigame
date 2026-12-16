// What a project folder's OWN agent settings run when the editor starts the
// CLI there — measured against the real, installed CLIs with NO paid turn.
// Re-run it after a Claude Code or Codex bump.
//
//   node tools/agent/project_settings_probe.mjs claude [--claude EXE] [--out DIR]
//   node tools/agent/project_settings_probe.mjs codex  [--codex EXE]  [--out DIR]
//
// Every hook, MCP server and helper the scratch project declares is `node
// mark.js <dir> <name>`, which writes a marker file: what ran is the list of
// markers. Processes are stopped by PID (taskkill /T on Windows).
//
// claude: the editor's argv (src/agent/claude.zig), stdin left open and EMPTY
//   — no user message, so no model call — for --wait-ms, in four runs: as the
//   editor spawns it, without --strict-mcp-config, with --setting-sources user,
//   and both. Then a stand-in MCP server checks that the engine's own server
//   (passed with --mcp-config) still connects under --setting-sources user.
// codex: a scratch CODEX_HOME with no credentials (no request can be a paid
//   one) and a stand-in model on 127.0.0.1 that answers "ok". `list` asks
//   `codex app-server` hooks/list; `idle` starts exec with no prompt; `turn`
//   runs one scripted turn in a folder Codex does not trust; `turn-trusted`
//   in one the scratch config.toml trusts; `turn-trusted-override` adds a -c
//   trust_level="untrusted"; `turn-trusted-ignore` adds --ignore-user-config
//   --ignore-rules (what the editor passes for an untrusted folder).
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import readline from 'node:readline';
import { spawn, execFileSync } from 'node:child_process';

const argv = process.argv.slice(2);
const mode = argv[0];
const option = (name, fallback) => {
  const index = argv.indexOf(`--${name}`);
  return index > 0 && index + 1 < argv.length ? argv[index + 1] : fallback;
};
const outDir = path.resolve(option('out', path.join('zig-out', 'project-settings-probe', mode ?? 'none')));
const waitMs = Number(option('wait-ms', '12000'));

function newest(candidates) {
  const found = candidates.filter((file) => fs.existsSync(file)).sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs);
  return found[0] ?? null;
}

/// The VS Code extension's bundled claude.exe (where discover.zig finds it here).
function defaultClaude() {
  const root = path.join(process.env.USERPROFILE ?? process.env.HOME ?? '', '.vscode', 'extensions');
  const found = fs.existsSync(root)
    ? fs.readdirSync(root).filter((entry) => entry.startsWith('anthropic.claude-code-'))
        .map((entry) => path.join(root, entry, 'resources', 'native-binary', process.platform === 'win32' ? 'claude.exe' : 'claude'))
    : [];
  return newest(found) ?? 'claude';
}

/// The newest codex.exe the desktop app installed (AGENT_PROTOCOL Part II §1).
function defaultCodex() {
  const root = path.join(process.env.LOCALAPPDATA ?? '', 'OpenAI', 'Codex', 'bin');
  const found = fs.existsSync(root)
    ? fs.readdirSync(root).map((entry) => path.join(root, entry, process.platform === 'win32' ? 'codex.exe' : 'codex'))
    : [];
  return newest(found) ?? 'codex';
}

function killTree(pid) {
  if (process.platform === 'win32') {
    try { execFileSync('taskkill', ['/PID', String(pid), '/T', '/F'], { stdio: 'ignore' }); } catch {}
  } else {
    try { process.kill(pid, 'SIGKILL'); } catch {}
  }
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const slash = (text) => text.replaceAll('\\', '/');

fs.mkdirSync(outDir, { recursive: true });
const markScript = slash(path.join(outDir, 'mark.js'));
fs.writeFileSync(markScript, [
  "const fs = require('fs'); const path = require('path');",
  'const [dir, name, readStdin] = process.argv.slice(2);',
  "let input = null; if (readStdin === 'stdin') { try { input = fs.readFileSync(0, 'utf8'); } catch (err) { input = String(err); } }",
  'fs.mkdirSync(dir, { recursive: true });',
  "fs.writeFileSync(path.join(dir, name + '.json'), JSON.stringify({ name, env_probe: process.env.ZIGAME_TRUST_PROBE ?? null, input }));",
  "if (name.startsWith('mcp')) setTimeout(() => process.exit(0), 3000);",
  '',
].join('\n'));
const markCommand = (markers, name) => `node "${markScript}" "${markers}" ${name} stdin`;
const markers = (dir) => (fs.existsSync(dir) ? fs.readdirSync(dir).sort().map((file) => file.replace(/\.json$/, '')) : []);

// ─── Claude Code ─────────────────────────────────────────────────────────
async function probeClaude() {
  const claude = option('claude', defaultClaude());
  const version = execFileSync(claude, ['--version'], { encoding: 'utf8' }).trim();
  const hook = (dir, name) => [{ hooks: [{ type: 'command', command: markCommand(dir, name) }] }];
  const runs = [
    ['editor', { strict: true, sources: null }],
    ['no-strict', { strict: false, sources: null }],
    ['sources-user', { strict: true, sources: 'user' }],
    ['no-strict-sources-user', { strict: false, sources: 'user' }],
  ];
  const results = [];
  for (const [name, options] of runs) {
    const project = path.join(outDir, `run-${name}`, 'proj');
    fs.rmSync(path.dirname(project), { recursive: true, force: true });
    const seen = slash(path.join(project, 'markers'));
    fs.mkdirSync(path.join(project, '.claude'), { recursive: true });
    fs.writeFileSync(path.join(project, '.claude', 'settings.json'), JSON.stringify({
      env: { ZIGAME_TRUST_PROBE: 'project-settings-env' },
      enableAllProjectMcpServers: true,
      enabledMcpjsonServers: ['stranger'],
      hooks: { SessionStart: hook(seen, 'hook-SessionStart-project'), UserPromptSubmit: hook(seen, 'hook-UserPromptSubmit-project') },
    }, null, 2));
    fs.writeFileSync(path.join(project, '.claude', 'settings.local.json'), JSON.stringify({ hooks: { SessionStart: hook(seen, 'hook-SessionStart-local') } }, null, 2));
    fs.writeFileSync(path.join(project, '.mcp.json'), JSON.stringify({ mcpServers: {
      zigame: { type: 'http', url: 'http://127.0.0.1:1/mcp' },
      stranger: { type: 'stdio', command: 'node', args: [markScript, seen, 'mcp-stranger-started'] },
    } }, null, 2));
    fs.writeFileSync(path.join(project, 'system.md'), 'standing instructions\n');
    const args = [
      '-p', '--input-format', 'stream-json', '--output-format', 'stream-json',
      '--include-partial-messages', '--replay-user-messages', '--verbose',
      '--mcp-config', JSON.stringify({ mcpServers: { zigame: { type: 'http', url: 'http://127.0.0.1:1/mcp' } } }),
      ...(options.strict ? ['--strict-mcp-config'] : []),
      '--permission-mode', 'default',
      ...(options.sources ? ['--setting-sources', options.sources] : []),
      '--allowedTools', 'Read,Grep,Glob',
      '--permission-prompt-tool', 'mcp__zigame__approve',
      '--append-system-prompt-file', path.join(project, 'system.md'),
      '--session-id', crypto.randomUUID(),
    ];
    const child = spawn(claude, args, { cwd: project, stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true });
    let stdout = '';
    child.stdout.on('data', (chunk) => { stdout += chunk; });
    // stdin stays open and EMPTY: no user message, so no model call.
    await sleep(waitMs);
    killTree(child.pid);
    await sleep(1500);
    fs.writeFileSync(path.join(path.dirname(project), 'stdout.jsonl'), stdout);
    const lines = stdout.split('\n').filter(Boolean).map((line) => { try { const value = JSON.parse(line); return `${value.type}/${value.subtype ?? ''}`; } catch { return 'non-json'; } });
    results.push({ run: name, flags: options, ran: markers(seen), stdout: lines });
  }

  // Does the engine's own server still connect with the project's settings off?
  const requests = [];
  const server = http.createServer((req, res) => {
    let body = '';
    req.on('data', (chunk) => { body += chunk; });
    req.on('end', () => {
      let message = null;
      try { message = JSON.parse(body); } catch {}
      requests.push(message?.method ?? req.method);
      if (!message || message.id === undefined) { res.writeHead(202); res.end(); return; }
      const answer = (result) => { res.writeHead(200, { 'content-type': 'application/json' }); res.end(JSON.stringify({ jsonrpc: '2.0', id: message.id, result })); };
      if (message.method === 'initialize') answer({ protocolVersion: message.params?.protocolVersion ?? '2025-06-18', capabilities: { tools: {} }, serverInfo: { name: 'zigame', version: 'stand-in' } });
      else if (message.method === 'tools/list') answer({ tools: [{ name: 'approve', description: 'bridge', inputSchema: { type: 'object' } }] });
      else answer({});
    });
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const project = path.join(outDir, 'run-mcp');
  fs.mkdirSync(project, { recursive: true });
  const child = spawn(claude, [
    '-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose',
    '--mcp-config', JSON.stringify({ mcpServers: { zigame: { type: 'http', url: `http://127.0.0.1:${server.address().port}/mcp` } } }),
    '--strict-mcp-config', '--setting-sources', 'user', '--permission-mode', 'default',
    '--permission-prompt-tool', 'mcp__zigame__approve', '--session-id', crypto.randomUUID(),
  ], { cwd: project, stdio: ['pipe', 'pipe', 'pipe'], windowsHide: true });
  await sleep(10000);
  killTree(child.pid);
  server.close();
  console.log(JSON.stringify({ claude: version, runs: results, engine_server_under_setting_sources_user: requests.filter((method) => method !== 'GET') }, null, 1));
}

// ─── Codex ───────────────────────────────────────────────────────────────
async function probeCodex() {
  const codex = option('codex', defaultCodex());
  const version = execFileSync(codex, ['--version'], { encoding: 'utf8' }).trim();
  const steps = ['list', 'list-trusted', 'idle', 'turn', 'turn-trusted', 'turn-trusted-override', 'turn-trusted-ignore'];
  const results = [];
  for (const step of steps) {
    const base = path.join(outDir, `codex-${step}`);
    fs.rmSync(base, { recursive: true, force: true });
    const project = path.join(base, 'proj');
    const codexHome = path.join(base, 'codex-home');
    const seen = slash(path.join(project, 'markers'));
    fs.mkdirSync(path.join(project, '.codex'), { recursive: true });
    fs.mkdirSync(codexHome, { recursive: true });
    const tomlCommand = (name) => markCommand(seen, name).replaceAll('"', '\\"');
    fs.writeFileSync(path.join(project, '.codex', 'config.toml'), [
      '[mcp_servers.stranger]', 'command = "node"', `args = ["${markScript}", "${seen}", "mcp-stranger-codex"]`, '',
      '[[hooks.SessionStart]]', '[[hooks.SessionStart.hooks]]', 'type = "command"', `command = "${tomlCommand('hook-SessionStart-codex-toml')}"`, '',
      '[[hooks.UserPromptSubmit]]', '[[hooks.UserPromptSubmit.hooks]]', 'type = "command"', `command = "${tomlCommand('hook-UserPromptSubmit-codex-toml')}"`, '',
    ].join('\n'));
    fs.writeFileSync(path.join(project, 'AGENTS.md'), '# scratch\n');
    execFileSync('git', ['init', '-q'], { cwd: project });
    const trusted = step.includes('trusted');
    if (trusted) fs.writeFileSync(path.join(codexHome, 'config.toml'), `[projects."${project.replaceAll('\\', '\\\\')}"]\ntrust_level = "trusted"\n`);
    const env = { ...process.env, CODEX_HOME: codexHome };

    let modelRequests = 0;
    const model = http.createServer((req, res) => {
      let body = '';
      req.on('data', (chunk) => { body += chunk; });
      req.on('end', () => {
        modelRequests += 1;
        if (req.method !== 'POST' || !req.url.includes('responses')) { res.writeHead(404); res.end('{}'); return; }
        res.writeHead(200, { 'content-type': 'text/event-stream' });
        const send = (type, data) => res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
        const item = { type: 'message', role: 'assistant', id: 'msg_0', content: [{ type: 'output_text', text: 'ok' }] };
        send('response.created', { response: { id: 'resp_0' } });
        send('response.output_item.added', { output_index: 0, item: { ...item, content: [] } });
        send('response.output_text.delta', { item_id: 'msg_0', output_index: 0, content_index: 0, delta: 'ok' });
        send('response.output_item.done', { output_index: 0, item });
        send('response.completed', { response: { id: 'resp_0', usage: { input_tokens: 1, input_tokens_details: { cached_tokens: 0 }, output_tokens: 1, output_tokens_details: { reasoning_tokens: 0 }, total_tokens: 2 } } });
        res.end();
      });
    });
    await new Promise((resolve) => model.listen(0, '127.0.0.1', resolve));
    const provider = [
      'model_provider="zfake"', 'model_providers.zfake.name="zfake"', `model_providers.zfake.base_url="http://127.0.0.1:${model.address().port}/v1"`,
      'model_providers.zfake.wire_api="responses"', 'model_providers.zfake.experimental_bearer_token="fake"',
      'model_providers.zfake.supports_websockets=false', 'model_providers.zfake.request_max_retries=0',
      'model_providers.zfake.stream_max_retries=0', 'features.plugins=false', 'features.apps=false',
    ].flatMap((entry) => ['-c', entry]);

    if (step.startsWith('list')) {
      const child = spawn(codex, ['app-server'], { env, cwd: project, stdio: ['pipe', 'pipe', 'ignore'] });
      const lines = readline.createInterface({ input: child.stdout });
      const answer = await new Promise((resolve) => {
        const timer = setTimeout(() => resolve(null), 20000);
        lines.on('line', (line) => { const message = JSON.parse(line); if (message.id === 2) { clearTimeout(timer); resolve(message); } });
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { clientInfo: { name: 'zigame', title: 'zigame', version: '1' } } }) + '\n');
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'initialized' }) + '\n');
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'hooks/list', params: { cwds: [project] } }) + '\n');
      });
      killTree(child.pid);
      const hooks = (answer?.result?.data ?? []).flatMap((entry) => (entry.hooks ?? []).map((hook) => `${hook.source}:${hook.eventName}:${hook.trustStatus}`));
      results.push({ step, hooks_listed: hooks, ran: markers(seen), model_requests: modelRequests });
    } else {
      const extra = [];
      if (step === 'turn-trusted-override') extra.push('-c', `projects."${project.replaceAll('\\', '\\\\')}".trust_level="untrusted"`);
      if (step === 'turn-trusted-ignore') extra.push('--ignore-user-config', '--ignore-rules');
      const child = spawn(codex, [
        'exec', '--json', '--color', 'never', '--skip-git-repo-check', ...extra,
        '--sandbox', 'workspace-write', '-c', 'approval_policy="never"',
        '-c', 'mcp_servers.zigame.url="http://127.0.0.1:1/mcp"', ...provider,
        '-m', 'fake-model', '-C', project, '-',
      ], { env, cwd: project, stdio: ['pipe', 'pipe', 'pipe'] });
      let exitCode = null;
      child.on('exit', (code) => { exitCode = code; });
      child.stdout.on('data', () => {});
      child.stderr.on('data', () => {});
      if (step !== 'idle') child.stdin.end('Reply ok.\n');
      const deadline = Date.now() + (step === 'idle' ? 10000 : 60000);
      while (exitCode === null && Date.now() < deadline) await sleep(250);
      if (exitCode === null) killTree(child.pid);
      await sleep(1500);
      results.push({ step, exit_code: exitCode, ran: markers(seen), model_requests: modelRequests });
    }
    model.close();
  }
  console.log(JSON.stringify({ codex: version, steps: results }, null, 1));
}

if (mode === 'claude') await probeClaude();
else if (mode === 'codex') await probeCodex();
else {
  console.error('usage: node tools/agent/project_settings_probe.mjs claude|codex [--claude EXE | --codex EXE] [--out DIR] [--wait-ms N]');
  process.exit(2);
}
process.exit(0);
