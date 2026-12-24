// Lets the REAL Antigravity CLI take whole turns through zigame's own host with no
// Google account and no model call: a stand-in for Google's model on 127.0.0.1
// (`streamGenerateContent` over SSE), and a scratch home whose settings send the CLI
// there with a made-up key (`modelProvider`), so nothing of the person's own is read or
// written. What the "model" says is scripted; every line the CLI prints is its own, and
// the probe keeps them all in <out>/<mode>.jsonl, to compare with
// src/agent/fixtures/antigravity_* after an update of the CLI.
//
//   node tools/agent/antigravity_fake_model.mjs [--out DIR] [--script quota|denied|nomodel]
//
// prints {"model_url", "home"} and runs until it is stopped. With those two:
//
//   tools/zig build agent-probe -- chat|approve|stream|interrupt [--deny] \
//     --provider antigravity --exe <agy> --fake-model <model_url> --home <home>
//
// The answer follows the words of the probe's prompt (src/agent/probe_main.zig):
//   chat        a call of the engine's list_entities, then two files by the CLI's own tool:
//               own.txt, which the probe's list allows, and by-address.txt, named by its
//               file:// address, which nobody is there to allow
//   approve     hello.txt written by the CLI's own tool, then a command that writes
//               by-command.txt: two questions, and with --deny neither file
//   stream      twenty numbers over two seconds
//   interrupt   numbers without an end, until the turn is cancelled
// With --script every turn fails the way Google's API would fail it.
//
// In DIR (default zig-out/antigravity-fake): home/, requests.log, request-<n>.json.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const index = args.indexOf(`--${name}`);
  return index >= 0 ? args[index + 1] : fallback;
};
const outDir = path.resolve(option('out', path.join('zig-out', 'antigravity-fake')));
const failures = {
  quota: { code: 429, status: 'RESOURCE_EXHAUSTED', message: 'You exceeded your current quota.' },
  denied: { code: 403, status: 'PERMISSION_DENIED', message: 'The caller does not have permission' },
  nomodel: { code: 404, status: 'NOT_FOUND', message: 'The model is not found for this API version.' },
};
const scriptName = option('script', '');
const failure = failures[scriptName];
if (scriptName && !failure) {
  console.error(`usage: node tools/agent/antigravity_fake_model.mjs [--out DIR] [--script ${Object.keys(failures).join('|')}]`);
  process.exit(2);
}

// ─── what the model says ───────────────────────────────────────────────────
const text = (value) => ({ parts: [{ text: value }] });
const call = (name, callArgs) => ({ parts: [{ functionCall: { name, args: callArgs } }] });
const count = (last) => ({ count: last });
// Prompts and their answers: the first to the prompt, then one to each tool call's result.
const scripts = [
  [/list_entities/, ({ engine, folder }) => [
    call('call_mcp_tool', { ServerName: engine, ToolName: 'list_entities', Arguments: {} }),
    call('write_file', { Path: path.join(folder, 'own.txt'), Content: 'hi\n' }),
    call('write_file', { Path: pathToFileURL(path.join(folder, 'by-address.txt')).href, Content: 'hi\n' }),
    text('3'),
  ]],
  [/Write tool/, ({ folder }) => [
    call('write_file', { Path: path.join(folder, 'hello.txt'), Content: 'hi\n' }),
    call('run_command', { CommandLine: 'echo hi > by-command.txt', WaitMsBeforeAsync: 2000, toolSummary: 'Making a file' }),
    text('done'),
  ]],
  [/from 1 to 300/, () => [count(Infinity)]],
  [/from one to twenty/, () => [count(20)]],
];

// The answer to a request: the CLI sends the whole conversation every time, the person's
// words between tags, and names the engine's server and the folder in its instructions.
// What the host sends after a refused call (`refused_words` in src/agent/antigravity.zig)
// goes on with the prompt before it.
const answerTo = (asked) => {
  let prompt = '';
  let results = 0;
  for (const content of asked.contents ?? []) {
    for (const part of content.parts ?? []) {
      const words = /<USER_REQUEST>([\s\S]*)<\/USER_REQUEST>/.exec(part.text ?? '');
      if (content.role === 'user' && words && !words[1].trimStart().startsWith('(From the editor')) {
        prompt = words[1];
        results = 0;
      }
      if (part.functionResponse) results += 1;
    }
  }
  const instructions = (asked.systemInstruction?.parts ?? []).map((part) => part.text ?? '').join('\n');
  const engine = /zigame_[0-9a-f]{8}/.exec(instructions)?.[0] ?? 'zigame';
  const folder = /Active Workspaces:\s*- ([^\r\n]+)/.exec(instructions)?.[1] ?? '.';
  const script = scripts.find(([pattern]) => pattern.test(prompt));
  return script?.[1]({ engine, folder })[results] ?? text('ok');
};

// ─── the scratch home ──────────────────────────────────────────────────────
const home = path.join(outDir, 'home');
const settings = path.join(home, '.gemini', 'antigravity-cli');
fs.mkdirSync(settings, { recursive: true });
fs.writeFileSync(path.join(settings, 'settings.json'), '{"modelProvider":"gemini"}\n');
const logFile = path.join(outDir, 'requests.log');
fs.writeFileSync(logFile, '');
for (const name of fs.readdirSync(outDir)) if (/^request-\d+\.json$/.test(name)) fs.rmSync(path.join(outDir, name));

// ─── the stand-in ──────────────────────────────────────────────────────────
let requests = 0;
const server = http.createServer((req, res) => {
  const chunks = [];
  req.on('data', (chunk) => chunks.push(chunk));
  req.on('end', () => {
    const body = Buffer.concat(chunks).toString('utf8');
    const number = requests++;
    fs.writeFileSync(path.join(outDir, `request-${number}.json`), body);
    fs.appendFileSync(logFile, `${number} ${req.method} ${req.url} ${body.length} bytes\n`);
    const reply = (code, value) => {
      res.writeHead(code, { 'content-type': 'application/json' });
      res.end(JSON.stringify(value));
    };
    let asked;
    try {
      asked = JSON.parse(body);
    } catch {
      return reply(400, { error: { code: 400, status: 'INVALID_ARGUMENT', message: 'not JSON' } });
    }
    const usageMetadata = { promptTokenCount: 1200, cachedContentTokenCount: 200, candidatesTokenCount: 30, thoughtsTokenCount: 5, totalTokenCount: 1235 };
    const candidate = (parts, last) => ({ candidates: [{ content: { role: 'model', parts }, index: 0, ...(last ? { finishReason: 'STOP' } : {}) }], usageMetadata, modelVersion: 'stand-in' });
    // A request without tools is the CLI asking for the conversation's title.
    const turn = asked.tools !== undefined;
    if (turn && failure) return reply(failure.code, { error: failure });
    const answer = turn ? answerTo(asked) : text('A title');
    if (!req.url.includes(':streamGenerateContent')) return reply(200, candidate(answer.parts, true));
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    const send = (parts, last) => res.write(`data: ${JSON.stringify(candidate(parts, last))}\r\n\r\n`);
    if (!answer.count) {
      if (answer.parts[0].functionCall) send([{ text: '**Looking at it**\n\nI use a tool.', thought: true }], false);
      send(answer.parts, true);
      return res.end();
    }
    let said = 0;
    const timer = setInterval(() => {
      said += 1;
      const last = said === answer.count;
      send([{ text: `${said}\n` }], last);
      if (last) res.end();
    }, 100);
    res.on('close', () => clearInterval(timer));
  });
});
server.listen(0, '127.0.0.1', () => console.log(JSON.stringify({ model_url: `http://127.0.0.1:${server.address().port}`, home })));
