#!/usr/bin/env node
// bin/lib/codex-no-tools-probe.mjs — BH-11928: does this codex command line give the
// model a tool? Run by cnt_probe (bin/lib/codex-no-tools.sh) before each no-tools call.
//
//   node codex-no-tools-probe.mjs <seconds> <model> <no-tools argument>...
//
// It starts a server on a free 127.0.0.1 port, runs `codex exec` with the same arguments
// against it, answers each request with one short message, and reads every request body.
// No vendor is called: the only provider is the loopback one, and analytics are off.
//
//   rc 0  at least one request came in, and no body offers a tool
//   rc 1  anything else: a tool, no request, a body that is not JSON, the time limit, or
//         a codex that did not start. One line on stdout says which.
//
// What counts as a tool, at any depth of the body: a non-empty `tools` or
// `additional_tools` list, or an object whose `type` is not a plain message type. The
// list of plain types is closed on purpose: codex 0.180.0 sends its tools in an
// `additional_tools` item inside `input` while `.tools` is empty, and the next CLI can
// have another place for them. A kind that this file does not know is a refusal.
import http from 'node:http';
import { spawn } from 'node:child_process';

const PLAIN = new Set(['message', 'input_text', 'output_text', 'text', 'input_image', 'reasoning', 'reasoning_text', 'summary_text']);

// A codex namespace holds its functions one level down.
const names = (t) => [t?.name || t?.type || 'unnamed', ...(Array.isArray(t?.tools) ? t.tools.map(names) : [])].join(' ');

// toolIn <value> — the names in the first tool list of a request body, or null.
function toolIn(v) {
  if (Array.isArray(v)) {
    for (const x of v) { const t = toolIn(x); if (t) return t; }
    return null;
  }
  if (v === null || typeof v !== 'object') return null;
  if (typeof v.type === 'string' && !PLAIN.has(v.type)) return v.name ? `${v.type} ${v.name}` : v.type;
  for (const k of ['tools', 'additional_tools']) {
    const list = Array.isArray(v[k]) ? v[k] : v[k] == null ? [] : [v[k]];
    if (list.length) return `${k}: ${list.map(names).join(' ')}`;
  }
  return toolIn(Object.values(v));
}

const [seconds, model, ...args] = process.argv.slice(2);
let requests = 0;
let why = '';
let child = null;
let ended = false;

function end() {
  if (ended) return;
  ended = true;
  if (!why && requests === 0) why = 'codex sent no request';
  // The whole group: the npm codex is a node process with the real binary under it.
  try { if (child?.pid) process.kill(-child.pid, 'SIGKILL'); } catch { /* it is gone */ }
  if (why) console.log(why.replace(/[^\x20-\x7e]/g, ' ').slice(0, 200));
  process.exit(why ? 1 : 0);
}

const server = http.createServer((req, res) => {
  const parts = [];
  req.on('data', (d) => parts.push(d));
  req.on('end', () => {
    if (req.method !== 'POST') { res.writeHead(404).end(); return; }
    requests += 1;
    try {
      const body = JSON.parse(Buffer.concat(parts).toString('utf8'));
      const tool = body !== null && typeof body === 'object' ? toolIn(body) : 'a body that is not an object';
      if (tool) why ||= `the request offers a tool (${tool})`;
    } catch { why ||= 'the request body is not JSON'; }
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    const send = (type, data) => res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
    send('response.created', { response: { id: 'probe' } });
    send('response.output_item.done', { output_index: 0, item: { type: 'message', role: 'assistant', id: 'probe-1', content: [{ type: 'output_text', text: 'ok' }] } });
    send('response.completed', { response: { id: 'probe', usage: { input_tokens: 1, output_tokens: 1, total_tokens: 2 } } });
    res.end();
  });
});

server.listen(0, '127.0.0.1', () => {
  const provider = `{name="probe",base_url="http://127.0.0.1:${server.address().port}/v1",wire_api="responses",stream_max_retries=0,request_max_retries=0}`;
  child = spawn('codex', ['exec', ...args, '-c', `model_providers.probe=${provider}`, '-c', 'model_provider="probe"',
    '-c', 'analytics.enabled=false', '-m', model, '-'], { stdio: ['pipe', 'ignore', 'ignore'], detached: true });
  child.stdin.on('error', () => {});
  child.stdin.end('Answer with the word ok.');
  child.on('error', () => { why ||= 'codex did not start'; end(); });
  child.on('exit', end);
});
setTimeout(() => { why ||= `the probe did not end in ${seconds} s`; end(); }, Number(seconds) * 1000);
