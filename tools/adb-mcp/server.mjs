import { execFile, spawn } from 'node:child_process';
import { posix } from 'node:path';
import { createInterface } from 'node:readline';
import { promisify } from 'node:util';
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { z } from 'zod';
import { registerDesktopTools } from './desktop-control.mjs';

const exec = promisify(execFile);
const adb = process.env.VIEWFILE_ADB || 'adb';
const packageName = 'com.viewfile.viewfile';
const storageRoot = '/storage/emulated/0';
const logTags = ['Watch', 'Sync', 'Scan', 'Search', 'Build', 'Su', 'Shizuku', 'Fs', 'Ops'];
const serialInput = z.string().min(1).max(255).regex(/^\S+$/).optional()
  .describe('ADB serial from viewfile_list_devices. Optional when one device is ready.');
const readOnly = { readOnlyHint: true, destructiveHint: false, openWorldHint: false };

const server = new McpServer({ name: 'viewfile-adb', version: '0.1.0' });

async function runAdb(args) {
  const { stdout } = await exec(adb, args, {
    encoding: 'utf8',
    timeout: 15_000,
    maxBuffer: 8 * 1024 * 1024,
    windowsHide: true,
  });
  return stdout.trim();
}

function readLogcat(args, limit, followSeconds) {
  return new Promise((resolve, reject) => {
    const child = spawn(adb, args, { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
    const lines = [];
    let truncated = false;
    let stderr = '';
    let timedOut = false;
    const reader = createInterface({ input: child.stdout });
    reader.on('line', (line) => {
      if (!line || line.startsWith('---------')) return;
      if (lines.length === limit) {
        lines.shift();
        truncated = true;
      }
      lines.push(line);
    });
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => { stderr = (stderr + chunk).slice(-4096); });
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill();
    }, (followSeconds || 15) * 1000);
    child.once('error', (error) => {
      clearTimeout(timer);
      reject(error);
    });
    child.once('close', (code) => {
      clearTimeout(timer);
      if (timedOut && !followSeconds) {
        reject(new Error('ADB logcat did not finish before the command limit.'));
      } else if (code !== 0 && !timedOut) {
        reject(new Error(stderr.trim() || 'ADB logcat exited with code ' + code + '.'));
      } else {
        resolve({ lines, truncated });
      }
    });
  });
}

async function listDevices() {
  const output = await runAdb(['devices', '-l']);
  const devices = [];
  for (const line of output.split(/\r?\n/)) {
    const row = /^(\S+)\s+(no permissions|\S+)(?:\s+(.*))?$/.exec(line);
    if (!row || line.startsWith('List of devices attached') || line.startsWith('*')) continue;
    const [, serial, state, details = ''] = row;
    const model = /\bmodel:(\S+)/.exec(details)?.[1] ?? null;
    devices.push({ serial, state, model });
  }
  return devices;
}

async function selectDevice(requested) {
  const devices = await listDevices();
  const preferred = requested ?? process.env.VIEWFILE_ADB_SERIAL ?? process.env.ANDROID_SERIAL;
  if (preferred) {
    const device = devices.find(({ serial }) => serial === preferred);
    if (!device) throw new Error('ADB device not found. Call viewfile_list_devices.');
    if (device.state !== 'device') throw new Error('ADB device state is ' + device.state + '.');
    return device.serial;
  }

  const ready = devices.filter(({ state }) => state === 'device');
  if (ready.length === 1) return ready[0].serial;
  if (ready.length > 1) throw new Error('Multiple devices are ready. Provide an ADB serial.');
  throw new Error('No ADB device is ready. Check USB debugging and authorization.');
}

function toolResult(handler) {
  return async (args) => {
    try {
      const data = await handler(args);
      return {
        content: [{ type: 'text', text: JSON.stringify(data, null, 2) }],
        structuredContent: data,
      };
    } catch (error) {
      const stderr = error.stderr?.trim();
      const message = error.code === 'ENOENT'
        ? 'ADB executable not found. Set VIEWFILE_ADB or add adb to PATH.'
        : error.killed
          ? 'ADB did not finish before the command limit.'
          : stderr || error.message;
      return { isError: true, content: [{ type: 'text', text: message }] };
    }
  };
}

server.registerTool('viewfile_list_devices', {
  description: 'List ADB devices, connection states and model names.',
  annotations: readOnly,
}, toolResult(async () => ({ devices: await listDevices() })));

server.registerTool('viewfile_status', {
  description: 'Read Android version, ViewFile installation, PID, foreground state, access and recent process exits.',
  inputSchema: { serial: serialInput },
  annotations: readOnly,
}, toolResult(async ({ serial: requested }) => {
  const serial = await selectDevice(requested);
  const shell = (...args) => runAdb(['-s', serial, 'shell', ...args]);
  const [model, release, api, packageInfo, activities, allFiles, pidText] = await Promise.all([
    shell('getprop', 'ro.product.model'),
    shell('getprop', 'ro.build.version.release'),
    shell('getprop', 'ro.build.version.sdk'),
    shell('dumpsys', 'package', packageName),
    shell('dumpsys', 'activity', 'activities'),
    shell('cmd', 'appops', 'get', packageName, 'MANAGE_EXTERNAL_STORAGE'),
    shell('pidof', packageName).catch((error) => {
      if (error.code === 1 && !error.stdout?.trim() && !error.stderr?.trim()) return '';
      throw error;
    }),
  ]);

  const resumed = activities.match(/^\s*(?:topResumedActivity|mResumedActivity|ResumedActivity)\b.*$/gm)
    ?? activities.match(/^\s*Resumed:\s+ActivityRecord.*$/gm) ?? [];
  const versionCode = /\bversionCode=(\d+)/.exec(packageInfo)?.[1];
  const recentExits = [];
  if (versionCode !== undefined && Number(api) >= 30) {
    const exitInfo = await shell('dumpsys', 'activity', 'exit-info', packageName);
    for (const block of exitInfo.split(/ApplicationExitInfo #\d+:/).slice(1, 6)) {
      const timeAndPid = /timestamp=(.+?)\s+pid=(\d+)/.exec(block);
      const reason = /\breason=(\d+)\s+\((.*?)\)\s+subreason=/.exec(block);
      if (timeAndPid && reason) {
        recentExits.push({
          timestamp: timeAndPid[1],
          pid: Number(timeAndPid[2]),
          reasonCode: Number(reason[1]),
          reason: reason[2],
        });
      }
    }
  }
  return {
    serial,
    model,
    androidRelease: release,
    androidApi: api ? Number(api) : null,
    installed: versionCode !== undefined,
    versionName: /^\s*versionName=(.+)$/m.exec(packageInfo)?.[1]?.trim() ?? null,
    versionCode: versionCode === undefined ? null : Number(versionCode),
    lastUpdateTime: /^\s*lastUpdateTime=(.+)$/m.exec(packageInfo)?.[1]?.trim() ?? null,
    pids: pidText ? pidText.split(/\s+/).map(Number) : [],
    foreground: resumed.length ? resumed.some((line) => line.includes(' ' + packageName + '/')) : null,
    allFilesAccess: allFiles || null,
    recentExits,
  };
}));

server.registerTool('viewfile_logs', {
  description: 'Read or briefly follow ViewFile logcat entries for sync, index publication and search.',
  inputSchema: {
    serial: serialInput,
    tags: z.array(z.enum(logTags)).min(1).max(logTags.length).optional(),
    priority: z.enum(['V', 'D', 'I', 'W', 'E', 'F']).default('I'),
    limit: z.number().int().min(1).max(400).default(80),
    followSeconds: z.number().int().min(1).max(25).optional()
      .describe('Collect live messages for up to 25 seconds.'),
    since: z.string().regex(/^(?:\d{4}-)?\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}$/).optional()
      .describe('Start at a device-local logcat time, for example 11-22 19:07:35.000.'),
  },
  annotations: readOnly,
}, toolResult(async ({ serial: requested, tags, priority, limit, since, followSeconds }) => {
  const serial = await selectDevice(requested);
  const selected = [...new Set(tags ?? ['Watch', 'Sync', 'Scan', 'Search'])];
  const args = ['-s', serial, 'logcat', '-v', 'threadtime'];
  if (!followSeconds) args.push('-d');
  if (since || followSeconds) args.push('-T', since ?? '1');
  args.push('-s', ...selected.map((tag) => 'ViewFile/' + tag + ':' + priority));
  return { serial, ...await readLogcat(args, limit, followSeconds) };
}));

server.registerTool('viewfile_java_crashes', {
  description: 'Read recent AndroidRuntime Java crash stacks belonging to ViewFile.',
  inputSchema: {
    serial: serialInput,
    limit: z.number().int().min(1).max(10).default(3),
  },
  annotations: readOnly,
}, toolResult(async ({ serial: requested, limit }) => {
  const serial = await selectDevice(requested);
  const { lines } = await readLogcat([
    '-s', serial, 'logcat', '-b', 'crash', '-d', '-v', 'threadtime', '-s', 'AndroidRuntime:E',
  ], 4000);
  const byPid = new Map();
  const crashes = [];
  for (const line of lines) {
    const entry = /^(\d{2}-\d{2} \S+)\s+(\d+)\s+\d+\s+[A-Z]\s+AndroidRuntime:\s?(.*)$/.exec(line);
    if (!entry) continue;
    const [, timestamp, pid, message] = entry;
    if (message.startsWith('FATAL EXCEPTION: ')) {
      byPid.set(pid, { timestamp, pid: Number(pid), thread: message.slice(17), stack: [] });
      continue;
    }
    const crash = byPid.get(pid);
    if (!crash) continue;
    if (message.startsWith('Process: ')) {
      const processName = message.slice(9).split(',')[0].trim();
      if (processName !== packageName && !processName.startsWith(packageName + ':')) {
        byPid.delete(pid);
        continue;
      }
      crash.process = processName;
      crashes.push(crash);
      continue;
    }
    if (crash.process && crash.stack.length < 80) crash.stack.push(message);
  }
  return { serial, crashes: crashes.slice(-limit).reverse() };
}));

function posixQuote(text) {
  return "'" + text.replaceAll("'", "'\\''") + "'";
}

server.registerTool('viewfile_storage_stat', {
  description: 'Read existence, file type, size and modification time for a shared-storage path.',
  inputSchema: {
    serial: serialInput,
    path: z.string().min(1).max(4096).describe('Absolute path under /sdcard or /storage/emulated/0.'),
  },
  annotations: readOnly,
}, toolResult(async ({ serial: requested, path }) => {
  if (/[\u0000-\u001f\u007f]/u.test(path) || path.split('/').includes('..')) {
    throw new Error('Invalid shared-storage path.');
  }
  const normalized = posix.normalize(path.replace(/^\/sdcard(?=\/|$)/, storageRoot)).replace(/\/$/, '');
  if (normalized !== storageRoot && !normalized.startsWith(storageRoot + '/')) {
    throw new Error('Path must be under /sdcard or /storage/emulated/0.');
  }
  const serial = await selectDevice(requested);
  let output;
  try {
    output = await runAdb(['-s', serial, 'shell', "stat -c '%F|%s|%Y' " + posixQuote(normalized)]);
  } catch (error) {
    if (error.code === 1 && /No such file or directory|Not a directory/.test(error.stderr ?? '')) {
      return { serial, path: normalized, exists: false };
    }
    throw error;
  }
  const [type, size, modified] = output.split('|');
  return {
    serial, path: normalized, exists: true, type,
    sizeBytes: Number(size),
    modifiedAtUnixSeconds: Number(modified),
  };
}));

registerDesktopTools(server, toolResult);

await server.connect(new StdioServerTransport());
