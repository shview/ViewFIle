import { open } from 'node:fs/promises';
import { request } from 'node:http';
import { join } from 'node:path';
import { z } from 'zod';

const stateSchema = z.object({
  version: z.literal(1),
  pid: z.number().int().min(1).max(0xffffffff),
  port: z.number().int().min(1).max(65535),
  token: z.string().min(1).max(512).regex(/^[A-Za-z0-9._~+/-]+=*$/u),
});

const stateMaxBytes = 4096;
const replyMaxBytes = 1024 * 1024;
const toolTimeoutMs = 20_000;
const startDesktop = 'Start ViewFile.exe with --mcp to enable desktop controls.';

function statePath() {
  const override = process.env.VIEWFILE_DESKTOP_STATE;
  if (override) return override;
  const appData = process.env.LOCALAPPDATA;
  if (!appData) {
    throw new Error('Set VIEWFILE_DESKTOP_STATE to the desktop control state file.');
  }
  return join(appData, 'ViewFile Desktop', 'DesktopControl.json');
}

// 状态文件里的 pid 是写这份状态的那个 ViewFile：进程没了就说明状态过期了，
// 别再连一个已经不在的端口（否则报的是连接错误，而不是"请重新启动"）。
function isProcessAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    // EPERM = 进程在，只是当前用户没权限给它发信号。
    return error.code === 'EPERM';
  }
}
async function readState(path) {
  let file;
  try {
    file = await open(path, 'r');
  } catch (error) {
    if (error.code === 'ENOENT') throw new Error(startDesktop);
    throw new Error('Cannot read the ViewFile desktop control state.');
  }
  const buffer = Buffer.alloc(stateMaxBytes + 1);
  let length;
  try {
    if (!(await file.stat()).isFile) {
      throw new Error('Desktop control state is not a file.');
    }
    ({ bytesRead: length } = await file.read(buffer, 0, buffer.length, 0));
  } catch {
    throw new Error('Cannot read the ViewFile desktop control state.');
  } finally {
    await file.close();
  }
  let state;
  try {
    if (length > stateMaxBytes) throw new Error('State exceeds maximum size.');
    const data = JSON.parse(buffer.toString('utf8', 0, length).replace(/^\uFEFF/u, ''));
    state = stateSchema.parse(data);
  } catch {
    throw new Error('Invalid ViewFile desktop control state. Restart ViewFile.exe with --mcp.');
  }
  // 状态过期（写它的进程已经不在）和"没启动过"对调用方是一回事。
  if (!isProcessAlive(state.pid)) throw new Error(startDesktop);
  return state;
}

function postControl({ port, token }, action, args, timeoutMs) {
  const body = Buffer.from(JSON.stringify({ ...args, action }), 'utf8');
  return new Promise((resolve, reject) => {
    const connection = request({
      agent: false,
      hostname: '127.0.0.1',
      family: 4,
      port,
      path: '/control',
      method: 'POST',
      signal: AbortSignal.timeout(timeoutMs),
      headers: {
        Authorization: 'Bearer ' + token,
        'Content-Type': 'application/json',
        'Content-Length': body.byteLength,
      },
    }, (response) => {
      const status = response.statusCode;
      if (status >= 300 && status < 400) {
        reject(new Error('Unexpected redirect from the ViewFile desktop bridge.'));
        connection.destroy();
        return;
      }
      const chunks = [];
      let bytes = 0;
      response.on('data', (chunk) => {
        bytes += chunk.length;
        if (bytes > replyMaxBytes) {
          reject(new Error('ViewFile desktop response exceeds its size limit.'));
          connection.destroy();
          return;
        }
        chunks.push(chunk);
      });
      response.once('error', () => reject(new Error('ViewFile desktop response was interrupted.')));
      response.once('end', () => resolve({ status, body: Buffer.concat(chunks).toString('utf8') }));
    });
    connection.once('error', (error) => {
      reject(new Error(error.name === 'AbortError'
        ? 'ViewFile desktop action timed out.'
        : 'Cannot connect to the ViewFile desktop bridge. ' + startDesktop));
    });
    connection.end(body);
  });
}

export async function callDesktop(action, args, {
  path = statePath(),
  timeoutMs = toolTimeoutMs,
} = {}) {
  const state = await readState(path);
  const response = await postControl(state, action, args, timeoutMs);
  if (response.status === 401) {
    throw new Error('ViewFile desktop authorization failed. Restart ViewFile.exe with --mcp.');
  }
  let data;
  try {
    data = JSON.parse(response.body);
  } catch {
    throw new Error('Invalid response from the ViewFile desktop bridge.');
  }
  if (data?.ok === false && typeof data.error === 'string' && data.error.trim()) {
    throw new Error(redactSecret(data.error, state.token));
  }
  if (response.status < 200 || response.status >= 300 ||
      data?.ok !== true || !Object.hasOwn(data, 'result')) {
    throw new Error('Invalid response from the ViewFile desktop bridge.');
  }
  return redactSecret(data.result, state.token);
}

// A bridge must not return its bearer secret to the MCP client, even in an error.
function redactSecret(value, token) {
  if (typeof value === 'string') return value.replaceAll(token, '[redacted]');
  if (Array.isArray(value)) return value.map((item) => redactSecret(item, token));
  if (value === null || typeof value !== 'object') return value;
  return Object.fromEntries(Object.entries(value).map(([key, item]) =>
    [redactSecret(key, token), redactSecret(item, token)]
  ));
}

export function registerDesktopTools(server, toolResult) {
  function add(name, description, action, inputSchema, readOnly = false) {
    server.registerTool('viewfile_desktop_' + name, {
      description,
      inputSchema,
      annotations: { readOnlyHint: readOnly, destructiveHint: false, openWorldHint: false },
    }, toolResult(async (args) => ({ result: await callDesktop(action, args ?? {}) })));
  }

  add('status', 'Read the running ViewFile Desktop workspace, source and index status.',
    'status', {}, true);
  add('detect_devices', 'Refresh the USB device list in the running ViewFile Desktop app.',
    'detectDevices', {});
  add('select_device', 'Select a known Android USB device in ViewFile Desktop.',
    'selectDevice', {
      serial: z.string().min(1).max(255).regex(/^\S+$/u).describe('Serial from desktop device detection.'),
    });
  add('switch_workspace', 'Switch the active ViewFile Desktop workspace.',
    'switchWorkspace', {
      workspace: z.enum(['files', 'space', 'snapshots']),
    });
  add('open_path', 'Navigate ViewFile Desktop to an indexed Android absolute path.',
    'openPath', {
      path: z.string().min(1).max(4096).startsWith('/').refine((path) => !path.includes('\u0000'))
        .describe('Indexed Android absolute path, starting with /.'),
    });
  add('search', 'Search the active ViewFile Desktop index and return a bounded result page.',
    'search', {
      query: z.string().max(4096).refine((query) => !query.includes('\u0000')),
      limit: z.number().int().min(1).max(50).default(20),
    });
}
