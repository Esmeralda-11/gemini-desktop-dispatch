#!/usr/bin/env node
/**
 * Zero-dependency MCP Stdio Server v1.3.2 for `gemini-desktop-dispatch`.
 * Exposes:
 * - `gemini_desktop_batch` (macOS Ask/Task mode switching, model switching, local `folder` mounting;
 *    cross-platform macOS & Windows 11 O(1) sidebar slicing, `context_files`,
 *    `repo_dir`/`repo_globs`/`git_diff` project & diff packing, `output_file`,
 *    single-task ephemeral Temporary Chat default in Ask mode, and `keep_history`)
 * - `gemini_desktop_followup` (in-place 2nd+ turn follow-up on an existing `conv_id`, with optional
 *    `model` on macOS and cross-platform `context_files`/`repo_dir`/`repo_globs`/`git_diff`)
 * - `gemini_desktop_wait`
 * - `gemini_desktop_doctor` (with optional `list_folders` on macOS)
 */
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DISPATCHER = path.join(__dirname, 'dispatcher.py');
const SERVER_VERSION = '1.3.2';
const MAX_OUTPUT_BYTES = 16 * 1024 * 1024;
const CLIENT_RPC_BUDGET_SEC = 165;
const MAX_WAIT_SECONDS = 120;
const MIN_WAIT_SECONDS = 15;

function isWindowsStoreStub(filePath) {
  return /\\Microsoft\\WindowsApps\\python(\d+(\.\d+)?)?\.exe$/i.test(filePath);
}

function parsePythonVersionDir(dirName) {
  const m = /^Python(\d)(\d+)(?:-(arm64|64|32))?$/i.exec(dirName);
  if (!m) return -1;
  const suffix = (m[3] || '').toLowerCase();
  let archBonus = 1;
  if (process.arch === 'arm64') {
    archBonus = suffix === 'arm64' ? 2 : suffix === '32' ? 0 : 1;
  } else if (process.arch === 'x64') {
    archBonus = suffix === '' || suffix === '64' ? 2 : suffix === '32' ? 1 : 0;
  }
  return (Number(m[1]) * 1000 + Number(m[2])) * 10 + archBonus;
}

function resolvePythonBin() {
  if (process.env.PYTHON_BIN && fs.existsSync(process.env.PYTHON_BIN)) {
    return process.env.PYTHON_BIN;
  }

  if (process.platform === 'win32') {
    const roots = [
      process.env.LOCALAPPDATA ? path.join(process.env.LOCALAPPDATA, 'Programs', 'Python') : '',
      process.env.ProgramFiles || '',
      'C:\\',
    ].filter(Boolean);

    const found = [];
    for (const root of roots) {
      try {
        if (!fs.existsSync(root)) continue;
        const dirs = fs.readdirSync(root).filter((d) => /^Python3\d+(?:-(?:arm64|64|32))?$/i.test(d));
        for (const d of dirs) {
          const exe = path.join(root, d, 'python.exe');
          if (fs.existsSync(exe)) {
            found.push({ score: parsePythonVersionDir(d), exe });
          }
        }
      } catch {
        // ignore unreadable directories
      }
    }
    if (found.length > 0) {
      found.sort((a, b) => b.score - a.score);
      return found[0].exe;
    }

    const pathDirs = (process.env.PATH || '').split(path.delimiter).filter(Boolean);
    for (const dir of pathDirs) {
      for (const exeName of ['python3.exe', 'python.exe']) {
        const cand = path.join(dir, exeName);
        try {
          if (fs.existsSync(cand) && !isWindowsStoreStub(cand)) {
            return cand;
          }
        } catch {
          // ignore
        }
      }
    }
    return 'python';
  }

  const candidates = [
    '/opt/homebrew/bin/python3',
    '/usr/local/bin/python3',
    '/opt/anaconda3/bin/python3',
    '/usr/bin/python3',
  ];
  for (const cand of candidates) {
    try {
      if (fs.existsSync(cand)) return cand;
    } catch {
      // ignore
    }
  }
  return 'python3';
}

const PYTHON_BIN = resolvePythonBin();

function killChildTree(child) {
  if (!child || child.exitCode !== null || child.killed) return;
  if (process.platform === 'win32' && child.pid) {
    try {
      const killer = spawn('taskkill', ['/PID', String(child.pid), '/T', '/F'], {
        stdio: 'ignore',
        windowsHide: true,
      });
      killer.unref();
      return;
    } catch {
      // fallback below
    }
  }
  try {
    child.kill('SIGTERM');
    setTimeout(() => {
      if (child.exitCode === null) {
        try {
          child.kill('SIGKILL');
        } catch {
          // ignore
        }
      }
    }, 3000).unref();
  } catch {
    // ignore
  }
}

let runQueue = Promise.resolve();

function enqueueRun(fn) {
  const enqueuedAt = Date.now();
  const next = runQueue.then(
    () => fn(enqueuedAt),
    () => fn(enqueuedAt)
  );
  runQueue = next.then(
    () => undefined,
    () => undefined
  );
  return next;
}

function assertNoNulArgs(args) {
  for (const arg of args) {
    if (String(arg).includes('\u0000')) {
      throw new Error('命令行参数包含非法 NUL 空字节，已拒绝执行');
    }
  }
}

function spawnDispatcherOnce(args, timeoutMs = 240_000, stdinText = null) {
  assertNoNulArgs(args);
  return new Promise((resolve, reject) => {
    const child = spawn(PYTHON_BIN, [DISPATCHER, ...args], {
      windowsHide: true,
      env: { ...process.env, PYTHONUTF8: '1', PYTHONIOENCODING: 'utf-8' },
      stdio: ['pipe', 'pipe', 'pipe'],
    });

    let stdoutChunks = [];
    let stderrChunks = [];
    let stdoutBytes = 0;
    let stderrBytes = 0;
    let timedOut = false;
    let overflowed = false;
    let settled = false;

    const finish = (err, val) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (err) reject(err);
      else resolve(val);
    };

    const timer = setTimeout(() => {
      timedOut = true;
      killChildTree(child);
      finish(new Error(`桌面端 Gemini 派单进程超时（>${Math.round(timeoutMs / 1000)} 秒）`));
    }, timeoutMs);

    child.stdout.on('data', (chunk) => {
      stdoutBytes += chunk.length;
      if (stdoutBytes > MAX_OUTPUT_BYTES) {
        overflowed = true;
        killChildTree(child);
        finish(new Error('桌面端 Gemini 返回数据超过 16MB 上限'));
        return;
      }
      stdoutChunks.push(chunk);
    });

    child.stderr.on('data', (chunk) => {
      stderrBytes += chunk.length;
      if (stderrBytes <= 2 * 1024 * 1024) {
        stderrChunks.push(chunk);
      }
    });

    child.on('error', (err) => {
      finish(err);
    });

    child.on('close', (code, signal) => {
      if (timedOut || overflowed) return;
      const stdout = Buffer.concat(stdoutChunks).toString('utf8').trim();
      const stderr = Buffer.concat(stderrChunks).toString('utf8').trim();
      if (stdout) {
        try {
          finish(null, JSON.parse(stdout));
          return;
        } catch {
          // fall through
        }
      }
      if (code !== 0) {
        finish(new Error(stderr || `dispatcher exited with code ${code ?? signal ?? 'unknown'}`));
        return;
      }
      finish(null, { ok: true, raw: stdout });
    });

    child.stdin.on('error', () => {
      // ignore EPIPE if Python exits early on arg error
    });
    if (stdinText !== null && stdinText !== undefined) {
      child.stdin.end(String(stdinText), 'utf8');
    } else {
      child.stdin.end();
    }
  });
}

function runDispatcher(args, timeoutMs = 240_000, stdinText = null) {
  return enqueueRun(() => spawnDispatcherOnce(args, timeoutMs, stdinText));
}

function runDispatcherWithQueueBudget(buildInvocation, estimatedSubmitSec, requestedWaitSec, hardMarginSec) {
  return enqueueRun((enqueuedAt) => {
    const queuedSec = Math.max(0, Math.ceil((Date.now() - enqueuedAt) / 1000));
    const remainingWallSec = CLIENT_RPC_BUDGET_SEC - queuedSec - estimatedSubmitSec;
    if (queuedSec > 0 && remainingWallSec < MIN_WAIT_SECONDS) {
      throw new Error(
        `前序桌面派单队列已占用 ${queuedSec} 秒，剩余协议预算不足以安全完成提交与等待，请稍后重试或改用 gemini_desktop_wait`
      );
    }
    const effectiveWaitSec = Math.max(
      MIN_WAIT_SECONDS,
      Math.min(requestedWaitSec, Math.max(MIN_WAIT_SECONDS, remainingWallSec))
    );
    const { args, stdinText } = buildInvocation(effectiveWaitSec);
    const totalTimeoutMs = (effectiveWaitSec + estimatedSubmitSec + hardMarginSec) * 1000;
    return spawnDispatcherOnce(args, totalTimeoutMs, stdinText);
  });
}

function validateRepoGlobsArg(raw, label) {
  if (raw === undefined || raw === null) return null;
  if (!Array.isArray(raw)) {
    throw new Error(`参数 ${label} 必须为非空字符串数组（如 ["src/**/*.py"]），实际收到 ${typeof raw}`);
  }
  const cleaned = [];
  for (let i = 0; i < raw.length; i += 1) {
    const item = raw[i];
    if (typeof item !== 'string' || !item.trim()) {
      throw new Error(`参数 ${label}[${i}] 必须为非空字符串`);
    }
    if (item.includes('\u0000')) {
      throw new Error(`参数 ${label}[${i}] 包含非法 NUL 空字节`);
    }
    cleaned.push(item.trim());
  }
  return cleaned;
}

function normalizeGitDiffArg(raw, label) {
  if (raw === undefined || raw === null || raw === false) {
    return { present: false, value: null };
  }
  if (raw === true) {
    return { present: true, value: 'working' };
  }
  if (typeof raw === 'string') {
    const trimmed = raw.trim();
    if (!trimmed) {
      throw new Error(`参数 ${label} 不能为空或纯空白字符串（若无需差异请传 false 或省略）`);
    }
    if (trimmed.includes('\u0000')) {
      throw new Error(`参数 ${label} 包含非法 NUL 空字节`);
    }
    return { present: true, value: trimmed };
  }
  throw new Error(`参数 ${label} 必须为布尔值或非空字符串（如 true / "working" / "staged" / "HEAD~1..HEAD"）`);
}

const TOOLS = [
  {
    name: 'gemini_desktop_batch',
    description:
      '将 1～4 个独立子任务后台无感并发委派给本机桌面端 Gemini（支持 macOS Gemini.app 与 Windows 11 Gemini.exe；消耗独立对话池额度、零抢焦点、等待期零主控令牌损耗）。双平台均支持本地参考文件直塞 context_files、本地项目目录与 Git 变更自动打包直塞（repo_dir / repo_globs / git_diff，支持 1～4 路并发审查）及结果落盘 output_file；macOS 端还支持自动切换「对话(ask) / 任务(task)」模式、自动切换模型（auto / hydrogen / neon / carbon）与任务模式单笔任务无感挂载已授权本地文件夹（folder）。',
    inputSchema: {
      type: 'object',
      properties: {
        tasks: {
          type: 'array',
          minItems: 1,
          maxItems: 4,
          description: '1 至 4 个并发子任务列表（若挂载本地文件夹 folder，单批仅限 1 个任务以防文件冲突）。',
          items: {
            type: 'object',
            properties: {
              title: { type: 'string', description: '子任务简短中文标题' },
              prompt: {
                type: 'string',
                description: '自包含任务要求（若有本地长文档请通过 context_files 传入绝对路径，无需在 prompt 里全文粘贴）',
              },
              mode: {
                type: 'string',
                enum: ['ask', 'task', 'current'],
                description: '可选：单任务模式覆盖（ask=对话模式，task=仅 macOS 任务模式，current=保持当前）',
              },
              model: {
                type: 'string',
                description: '可选：单任务模型覆盖（仅 macOS 支持自动切换：auto 仅对话模式可用；hydrogen=日常帮助；neon=更深入的分析；carbon=代码和复杂工作）',
              },
              folder: {
                type: 'string',
                description: '可选：仅 macOS 任务模式要挂载的已授权本地文件夹绝对路径或名称（如 ~/Documents/MyProject 或 Documents；传入时自动切至 task 模式，单批仅限 1 个任务）',
              },
              context_files: {
                type: 'array',
                description: '可选：需附带给桌面端阅读的本地文件绝对路径列表（纯代码读盘拼接，严禁传凭据/密钥文件）',
                items: { type: 'string' },
              },
              repo_dir: {
                type: 'string',
                description: '可选（macOS 与 Windows 11 通用）：本地项目目录或 Git 代码库绝对路径，后台自动过滤依赖/二进制/密钥后打包目录树与源码直塞提示词（支持 1～4 路并发）',
              },
              repo_globs: {
                type: 'array',
                description: '可选：搭配 repo_dir 使用的文件路径过滤规则数组（如 ["src/**/*.py", "README.md"]）',
                items: { type: 'string' },
              },
              git_diff: {
                anyOf: [{ type: 'boolean' }, { type: 'string', minLength: 1 }],
                description: '可选：搭配 repo_dir 提取 Git 变更差异（true / "working"=工作区与暂存区差异，"staged"=仅暂存区差异，或分支/提交范围如 "HEAD~2..HEAD"）',
              },
              output_file: {
                type: 'string',
                description: '可选：将桌面端生成的完整 Markdown 直接写入该本地绝对路径，默认仅向主控回传路径与摘要以节省上下文',
              },
              return_full_text: {
                type: 'boolean',
                description: '可选：即使指定了 output_file 也同时在返回结果中内联完整正文（默认 false）',
              },
              keep_history: {
                type: 'boolean',
                description: '可选：单笔对话任务是否保留在侧边栏以备后续追问（对话模式默认 false 走临时对话阅后即焚；多笔并发或任务模式自动保留）',
              },
            },
            required: ['prompt'],
          },
        },
        mode: {
          type: 'string',
          enum: ['ask', 'task', 'current'],
          description: '可选全局默认模式：ask（对话，macOS 无 folder 时默认）/ task（仅 macOS 任务模式，传入 folder 时自动启用）/ current（保持桌面端当前模式）。',
        },
        model: {
          type: 'string',
          description: '可选全局默认模型（仅 macOS 自动切换）：auto（仅对话模式）/ hydrogen / neon / carbon，或任意模型名称子串；省略时沿用桌面端当前模型。',
        },
        folder: {
          type: 'string',
          description: '可选全局本地文件夹绝对路径或名称（仅 macOS 任务模式单笔任务支持，须已授权于 Gemini.app 文件夹列表；Windows 请改用 repo_dir）。',
        },
        repo_dir: {
          type: 'string',
          description: '可选全局本地项目或 Git 仓库绝对路径（macOS 与 Windows 11 通用），自动打包目录树与过滤后源码直塞提示词。',
        },
        repo_globs: {
          type: 'array',
          description: '可选全局 repo_dir 文件过滤规则数组（如 ["src/**/*.ts"]）。',
          items: { type: 'string' },
        },
        git_diff: {
          anyOf: [{ type: 'boolean' }, { type: 'string', minLength: 1 }],
          description: '可选全局 Git 差异开关（搭配 repo_dir：true / "working" / "staged" / "HEAD~1..HEAD"）。',
        },
        keep_history: {
          type: 'boolean',
          description: '全局开关：为 true 时单笔对话任务也保留在侧边栏并返回可追问的 conv_id（默认 false）。',
        },
        wait_seconds: {
          type: 'integer',
          minimum: 15,
          maximum: 120,
          description: '本次调用在本地静默等待的最大秒数（封顶 120 秒，并按排队时间与多任务提交耗时动态收紧，避免撞上客户端 3 分钟 MCP 超时丢失 job_id；未收齐时返回 job_id 供 gemini_desktop_wait 续等）。',
        },
      },
      required: ['tasks'],
    },
  },
  {
    name: 'gemini_desktop_followup',
    description:
      '在桌面端 Gemini（macOS / Windows 11）已有的会话编号 conv_id（如 sidebar.conversation.c_xxx）上直接原地发起二轮或多轮追问微调，无需重复发送前序长背景；双平台支持补充 context_files / repo_dir / repo_globs / git_diff，macOS 端支持按需切换模型。',
    inputSchema: {
      type: 'object',
      properties: {
        conv_id: {
          type: 'string',
          description: '前序任务返回的会话编号（形如 sidebar.conversation.c_...）',
        },
        prompt: {
          type: 'string',
          description: '本轮追问或修改指令',
        },
        model: {
          type: 'string',
          description: '可选：仅 macOS 支持，本轮追问前切换到指定模型（如 hydrogen / neon / carbon / auto）',
        },
        context_files: {
          type: 'array',
          description: '可选：本轮补充的本地参考文件绝对路径列表',
          items: { type: 'string' },
        },
        repo_dir: {
          type: 'string',
          description: '可选（双平台通用）：本轮追问附带的本地项目或 Git 代码库绝对路径',
        },
        repo_globs: {
          type: 'array',
          description: '可选：搭配 repo_dir 的文件过滤规则数组',
          items: { type: 'string' },
        },
        git_diff: {
          anyOf: [{ type: 'boolean' }, { type: 'string', minLength: 1 }],
          description: '可选：搭配 repo_dir 提取 Git 变更差异（true / "working" / "staged" / 提交范围）',
        },
        output_file: {
          type: 'string',
          description: '可选：将追问后的新回复直接写入该本地绝对路径',
        },
        return_full_text: {
          type: 'boolean',
          description: '可选：指定 output_file 时是否同时返回完整正文',
        },
        wait_seconds: {
          type: 'integer',
          minimum: 15,
          maximum: 120,
          description: '本地静默等待秒数（默认 105 秒，封顶 120 秒并动态扣除排队耗时，避免撞上客户端 3 分钟 MCP 超时）。',
        },
      },
      required: ['conv_id', 'prompt'],
    },
  },
  {
    name: 'gemini_desktop_wait',
    description:
      '继续在本地静默等待尚未收齐的桌面端 Gemini 批次任务（传入 job_id；若 macOS 任务模式因本地权限审批暂停，在桌面端点击允许后调用本工具继续收齐）。',
    inputSchema: {
      type: 'object',
      properties: {
        job_id: { type: 'string', description: '批次编号 job_id' },
        wait_seconds: {
          type: 'integer',
          minimum: 15,
          maximum: 120,
          description: '继续等待的最大秒数（默认 105 秒，封顶 120 秒并动态扣除排队耗时，避免撞上客户端 3 分钟 MCP 超时）。',
        },
      },
      required: ['job_id'],
    },
  },
  {
    name: 'gemini_desktop_doctor',
    description:
      '自检本机桌面端 Gemini（macOS Gemini.app / Windows 11 Gemini.exe）窗口状态、当前模式、当前模型、已挂载文件夹、顶部定长切片耗时与焦点零抢占状态；macOS 端可选列出已授权文件夹清单。',
    inputSchema: {
      type: 'object',
      properties: {
        list_folders: {
          type: 'boolean',
          description: '可选：为 true 时额外读取 macOS 任务模式下 Gemini.app 已授权的本地文件夹清单（默认 false）。',
        },
      },
    },
  },
];

let stdoutBroken = false;
process.stdout.on('error', (err) => {
  if (err && err.code === 'EPIPE') {
    stdoutBroken = true;
    process.exit(0);
  }
});

function sendRpc(obj) {
  if (stdoutBroken) return;
  try {
    process.stdout.write(JSON.stringify(obj) + '\n');
  } catch {
    stdoutBroken = true;
  }
}

function sendToolResult(id, res) {
  sendRpc({
    jsonrpc: '2.0',
    id,
    result: {
      content: [{ type: 'text', text: JSON.stringify(res, null, 2) }],
      ...(res && res.ok === false ? { isError: true } : {}),
    },
  });
}

function sendToolError(id, message) {
  sendRpc({
    jsonrpc: '2.0',
    id,
    result: {
      content: [{ type: 'text', text: JSON.stringify({ ok: false, error: message }, null, 2) }],
      isError: true,
    },
  });
}

function clampWaitSeconds(raw, fallback = 105) {
  if (raw === undefined || raw === null || raw === '') return fallback;
  const n = Number(raw);
  if (!Number.isFinite(n)) return fallback;
  return Math.min(MAX_WAIT_SECONDS, Math.max(MIN_WAIT_SECONDS, Math.round(n)));
}

async function handleRequest(msg) {
  if (!msg || typeof msg !== 'object') return;
  const { id, method, params } = msg;
  if (id === undefined || id === null) return;

  try {
    if (method === 'initialize') {
      sendRpc({
        jsonrpc: '2.0',
        id,
        result: {
          protocolVersion: params?.protocolVersion || '2024-11-05',
          capabilities: { tools: {} },
          serverInfo: { name: 'gemini-desktop-dispatch', version: SERVER_VERSION },
        },
      });
      return;
    }

    if (method === 'ping') {
      sendRpc({ jsonrpc: '2.0', id, result: {} });
      return;
    }

    if (method === 'tools/list') {
      sendRpc({ jsonrpc: '2.0', id, result: { tools: TOOLS } });
      return;
    }

    if (method === 'tools/call') {
      const name = params?.name;
      const args = params?.arguments && typeof params.arguments === 'object' ? params.arguments : {};

      try {
        if (name === 'gemini_desktop_doctor') {
          const cliArgs = ['doctor'];
          if (args.list_folders) cliArgs.push('--list-folders');
          const res = await runDispatcher(cliArgs, 60_000);
          sendToolResult(id, res);
          return;
        }

        if (name === 'gemini_desktop_batch') {
          if (!Array.isArray(args.tasks) || args.tasks.length === 0) {
            sendToolError(id, '参数 tasks 必须为包含 1～4 个任务的非空数组');
            return;
          }
          const globalGlobs = validateRepoGlobsArg(args.repo_globs, 'repo_globs');
          const globalGitDiff = normalizeGitDiffArg(args.git_diff, 'git_diff');

          const sanitizedTasks = args.tasks.map((task, idx) => {
            if (!task || typeof task !== 'object' || Array.isArray(task)) return task;
            const copyTask = { ...task };
            if ('repo_globs' in copyTask && copyTask.repo_globs !== null && copyTask.repo_globs !== undefined) {
              copyTask.repo_globs = validateRepoGlobsArg(copyTask.repo_globs, `tasks[${idx}].repo_globs`);
            }
            if ('git_diff' in copyTask) {
              const norm = normalizeGitDiffArg(copyTask.git_diff, `tasks[${idx}].git_diff`);
              copyTask.git_diff = norm.present ? norm.value : false;
            }
            return copyTask;
          });

          const perTaskEstSubmit = process.platform === 'win32' ? 35 : 22;
          const estimatedSubmitSec = args.tasks.length * perTaskEstSubmit;
          const defaultBatchWait = Math.max(
            MIN_WAIT_SECONDS,
            Math.min(MAX_WAIT_SECONDS, CLIENT_RPC_BUDGET_SEC - estimatedSubmitSec)
          );
          const requestedWaitSec = clampWaitSeconds(args.wait_seconds, defaultBatchWait);
          const hardMarginSec = process.platform === 'win32' ? 95 : 75;

          const res = await runDispatcherWithQueueBudget(
            (effectiveWaitSec) => {
              const cliArgs = ['run', '--tasks-stdin', `--timeout=${effectiveWaitSec}`];
              if (args.mode) cliArgs.push(`--mode=${String(args.mode)}`);
              if (args.model) cliArgs.push(`--model=${String(args.model)}`);
              if (args.folder) cliArgs.push(`--folder=${String(args.folder)}`);
              if (args.repo_dir) cliArgs.push(`--repo-dir=${String(args.repo_dir)}`);
              if (globalGlobs) {
                for (const g of globalGlobs) {
                  cliArgs.push(`--repo-glob=${g}`);
                }
              }
              if (globalGitDiff.present) {
                cliArgs.push(`--git-diff=${globalGitDiff.value}`);
              }
              if (args.keep_history) cliArgs.push('--keep-history');
              return { args: cliArgs, stdinText: JSON.stringify(sanitizedTasks) };
            },
            estimatedSubmitSec,
            requestedWaitSec,
            hardMarginSec
          );
          sendToolResult(id, res);
          return;
        }

        if (name === 'gemini_desktop_followup') {
          const convId = String(args.conv_id || '').trim();
          const prompt = String(args.prompt || '').trim();
          if (!convId) {
            sendToolError(id, '参数 conv_id 不能为空，请传入前序任务返回的会话编号（如 sidebar.conversation.c_xxx）');
            return;
          }
          if (!prompt) {
            sendToolError(id, '参数 prompt 不能为空');
            return;
          }
          const validatedGlobs = validateRepoGlobsArg(args.repo_globs, 'repo_globs');
          const normGitDiff = normalizeGitDiffArg(args.git_diff, 'git_diff');

          const estimatedSubmitSec = process.platform === 'win32' ? 35 : 22;
          const requestedWaitSec = clampWaitSeconds(args.wait_seconds, 105);
          const singleTask = [
            {
              title: '二轮追问微调',
              conv_id: convId,
              prompt,
              ...(args.model ? { model: String(args.model) } : {}),
              ...(args.context_files !== undefined ? { context_files: args.context_files } : {}),
              ...(args.repo_dir ? { repo_dir: String(args.repo_dir) } : {}),
              ...(validatedGlobs !== null ? { repo_globs: validatedGlobs } : {}),
              ...(normGitDiff.present ? { git_diff: normGitDiff.value } : {}),
              ...(args.output_file ? { output_file: args.output_file } : {}),
              ...(args.return_full_text !== undefined ? { return_full_text: args.return_full_text } : {}),
            },
          ];
          const res = await runDispatcherWithQueueBudget(
            (effectiveWaitSec) => ({
              args: ['run', '--tasks-stdin', `--timeout=${effectiveWaitSec}`],
              stdinText: JSON.stringify(singleTask),
            }),
            estimatedSubmitSec,
            requestedWaitSec,
            process.platform === 'win32' ? 90 : 70
          );
          sendToolResult(id, res);
          return;
        }

        if (name === 'gemini_desktop_wait') {
          const jobId = String(args.job_id || '').trim();
          if (!jobId) {
            sendToolError(id, '参数 job_id 不能为空');
            return;
          }
          const requestedWaitSec = clampWaitSeconds(args.wait_seconds, 105);
          const res = await runDispatcherWithQueueBudget(
            (effectiveWaitSec) => ({
              args: ['wait', `--job-id=${jobId}`, `--timeout=${effectiveWaitSec}`],
              stdinText: null,
            }),
            10,
            requestedWaitSec,
            60
          );
          sendToolResult(id, res);
          return;
        }

        sendRpc({
          jsonrpc: '2.0',
          id,
          error: { code: -32601, message: `Unknown tool: ${name}` },
        });
        return;
      } catch (toolErr) {
        sendToolError(id, `桌面端 Gemini 派单执行异常: ${toolErr?.message || String(toolErr)}`);
        return;
      }
    }

    sendRpc({
      jsonrpc: '2.0',
      id,
      error: { code: -32601, message: `Method not found: ${method}` },
    });
  } catch (err) {
    sendRpc({
      jsonrpc: '2.0',
      id,
      error: { code: -32603, message: `Internal error: ${err?.message || String(err)}` },
    });
  }
}

const rl = readline.createInterface({ input: process.stdin, terminal: false });
rl.on('line', (line) => {
  const trimmed = line.trim();
  if (!trimmed || trimmed.startsWith('Content-Length:')) return;
  try {
    const parsed = JSON.parse(trimmed);
    handleRequest(parsed).catch((err) => {
      if (parsed && parsed.id !== undefined && parsed.id !== null) {
        sendRpc({
          jsonrpc: '2.0',
          id: parsed.id,
          error: { code: -32603, message: String(err?.message || err) },
        });
      }
    });
  } catch {
    // Ignore malformed or non-JSON lines
  }
});

rl.on('close', () => {
  runQueue.finally(() => process.exit(0));
});
