import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, rm, rmdir, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { callDesktop } from './desktop-control.mjs';

const token = 'temporary-fixture-token-of-valid-length';
const serverPath = fileURLToPath(new URL('./server.mjs', import.meta.url));

async function fixture(t, respond) {
  const temp = await mkdtemp(join(tmpdir(), 'viewfile-desktop-mcp-'));
  const path = join(temp, 'DesktopControl.json');
  const calls = [];
  const server = createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const payload = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    calls.push({
      path: req.url,
      method: req.method,
      authorization: req.headers.authorization,
      ...payload,
    });
    respond(payload, res);
  });
  t.after(async () => {
    server.closeAllConnections();
    if (server.listening) await new Promise((resolve) => server.close(resolve));
    await rm(path, { force: true });
    await rmdir(temp);
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const info = server.address();
  await writeFile(path, JSON.stringify({ version: 1, pid: process.pid, port: info.port, token }));
  return { path, calls };
}

function reply(res, content) {
  res.setHeader('Content-Type', 'application/json');
  res.end(JSON.stringify(content));
}

test('stdio MCP registers and invokes the six allowlisted desktop actions', async (t) => {
  const { path, calls } = await fixture(t, (payload, res) =>
    reply(res, { ok: true, result: payload })
  );
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [serverPath],
    env: { VIEWFILE_DESKTOP_STATE: path },
  });
  const client = new Client({ name: 'viewfile-desktop-test', version: '1.0.0' });
  t.after(async () => await client.close());
  await client.connect(transport);

  const { tools } = await client.listTools();
  const available = tools.filter((tool) => tool.name.startsWith('viewfile_desktop_'))
    .map((tool) => tool.name).sort();
  assert.deepEqual(available, [
    'viewfile_desktop_detect_devices',
    'viewfile_desktop_open_path',
    'viewfile_desktop_search',
    'viewfile_desktop_select_device',
    'viewfile_desktop_status',
    'viewfile_desktop_switch_workspace',
  ]);

  const cases = [
    ['status', {}, { action: 'status' }],
    ['detect_devices', {}, { action: 'detectDevices' }],
    ['select_device', { serial: 'ABC123' }, { action: 'selectDevice', serial: 'ABC123' }],
    ['switch_workspace', { workspace: 'space' }, { action: 'switchWorkspace', workspace: 'space' }],
    ['open_path', { path: '/相册/旅行 ' }, { action: 'openPath', path: '/相册/旅行 ' }],
    ['search', { query: '旅行' }, { action: 'search', query: '旅行', limit: 20 }],
    ['search', { query: '' }, { action: 'search', query: '', limit: 20 }],
    ['search', { query: '旅行', limit: 50 }, { action: 'search', query: '旅行', limit: 50 }],
  ];
  for (const [name, args, expected] of cases) {
    const response = await client.callTool({ name: 'viewfile_desktop_' + name, arguments: args });
    assert.notEqual(response.isError, true);
    assert.deepEqual(response.structuredContent, { result: expected });
    assert.ok(!JSON.stringify(response).includes(token));
    const call = calls[calls.length - 1];
    assert.equal(call.method, 'POST');
    assert.equal(call.authorization, 'Bearer ' + token);
    assert.equal(call.action, expected.action);
  }
  assert.equal(calls[0].path, '/control');

  for (const [name, args] of [
    ['open_path', { path: '/a\u0000b' }],
    ['open_path', { path: 'C:\\Windows' }],
    ['search', { query: 'abc', limit: 51 }],
    ['search', { query: 'a\u0000b' }],
    ['switch_workspace', { workspace: 'adb' }],
    ['select_device', { serial: '-s another' }],
  ]) {
    const response = await client.callTool({ name: 'viewfile_desktop_' + name, arguments: args });
    assert.equal(response.isError, true);
  }
  assert.equal(calls.length, cases.length);
});

test('never redirects and redacts the token from both success and failure', async (t) => {
  const { path, calls } = await fixture(t, ({ action }, res) => {
    if (action === 'detectDevices') {
      res.writeHead(302, { Location: 'http://127.0.0.1:1/elsewhere' });
      return res.end();
    }
    if (action === 'search') {
      res.statusCode = 409;
      return reply(res, { ok: false, error: 'Action unavailable: ' + token });
    }
    reply(res, { ok: true, result: { detail: token } });
  });
  assert.deepEqual(await callDesktop('status', {}, { path }), { detail: '[redacted]' });
  await assert.rejects(callDesktop('search', {}, { path }), /Action unavailable: \[redacted\]/);
  await assert.rejects(callDesktop('detectDevices', {}, { path }), /Unexpected redirect/);
  assert.equal(calls.length, 3);
});

test('bounds time and rejects malformed state without leaking it', async (t) => {
  const { path, calls } = await fixture(t, () => {});
  await assert.rejects(callDesktop('status', {}, { path, timeoutMs: 50 }), /timed out/);
  await writeFile(path, JSON.stringify({ version: 1, pid: process.pid, port: 0, token }));
  await assert.rejects(callDesktop('status', {}, { path }), (error) =>
    /Invalid ViewFile desktop control state/.test(error.message) && !error.message.includes(token));
  assert.equal(calls.length, 1);
});

test('a state file left behind by a dead process is reported as "start ViewFile"', async (t) => {
  const temp = await mkdtemp(join(tmpdir(), 'viewfile-desktop-dead-'));
  const path = join(temp, 'DesktopControl.json');
  t.after(async () => {
    await rm(path, { force: true });
    await rmdir(temp);
  });
  // 4,000,000 is above any real pid window on Windows, so it cannot be alive.
  await writeFile(path, JSON.stringify({ version: 1, pid: 4_000_000, port: 1, token }));
  const error = await callDesktop('status', {}, { path }).then(
    () => assert.fail('a dead pid must not be used'),
    (reason) => reason,
  );
  assert.match(error.message, /Start ViewFile\.exe with --mcp/u);
});