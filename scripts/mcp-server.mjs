#!/usr/bin/env node
/**
 * Zero-dependency MCP Stdio Server v1.4.0 for `gemini-desktop-dispatch`.
 * Exposes:
 * - `gemini_desktop_batch` (macOS Ask/Task mode switching, model switching, local `folder` mounting;
 *    cross-platform macOS & Windows 11 O(1) sidebar slicing, `context_files`,
 *    `repo_dir`/`repo_globs`/`git_diff` project & diff packing, `output_file`,
 *    single-task ephemeral Temporary Chat default in Ask mode, and `keep_history`)
 * - `gemini_desktop_followup` (in-place 2nd+ turn follow-up on an existing `conv_id`, with optional
 *    `model` on macOS and cross-platform `context_files`/`repo_dir`/`repo_globs`/`git_diff`)
 * - `gemini_desktop_wait`
 * - `gemini_desktop_doctor` (with optional `list_folders` on macOS)
 * - `gemini_desktop_slot` (persistent 4-slot pool `slot-1..4`, off-queue)
 * - `gemini_desktop_factory` (async QC / 1-round auto-rework factory scheduler & static live dashboard, off-queue)
 * - `gemini_api_run` (dual-engine `gemini-api` pool router/executor/usage ledger, off-queue)
 */
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DISPATCHER = path.join(__dirname, 'dispatcher.py');
const SERVER_VERSION = '1.4.0';
const MAX_OUTPUT_BYTES = 16 * 1024 * 1024;
const CLIENT_RPC_BUDGET_SEC = 165;
const MAX_WAIT_SECONDS = 120;
const MIN_WAIT_SECONDS = 15;
const MAX_FACTORY_TICK_WAIT_SEC = 120;
const MAX_FACTORY_TICK_TIMEOUT_MS = CLIENT_RPC_BUDGET_SEC * 1000;
const MAX_SMOKE_M2_TIMEOUT_SEC = 135;
const MAX_SMOKE_M2_TIMEOUT_MS = CLIENT_RPC_BUDGET_SEC * 1000;

const SCRIPT_LABELS = {
  'dispatcher.py': '桌面端 Gemini 派单进程',
  'slot_manager.py': '槽位管理进程 (slot_manager.py)',
  'factory_scheduler.py': '工坊调度进程 (factory_scheduler.py)',
  'api_pool.py': '官方接口池进程 (api_pool.py)',
  'dashboard_renderer.py': '状态看板渲染进程 (dashboard_renderer.py)',
};

const TOOL_LABELS = {
  gemini_desktop_batch: '桌面端 Gemini 批量派单',
  gemini_desktop_followup: '桌面端 Gemini 多轮追问',
  gemini_desktop_wait: '桌面端 Gemini 等待收齐',
  gemini_desktop_doctor: '桌面端 Gemini 环境自检',
  gemini_desktop_slot: '槽位管理 (gemini_desktop_slot)',
  gemini_desktop_factory: '工坊调度 (gemini_desktop_factory)',
  gemini_api_run: '官方接口池 (gemini_api_run)',
};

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

function signalPosixTree(child, signal) {
  if (process.platform !== 'win32' && child.pid) {
    try {
      process.kill(-child.pid, signal);
      return;
    } catch {
      // Fall back to direct child signal if process group already exited
    }
  }
  try {
    child.kill(signal);
  } catch {
    // ignore
  }
}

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
  signalPosixTree(child, 'SIGTERM');
  setTimeout(() => {
    if (child.exitCode === null) {
      signalPosixTree(child, 'SIGKILL');
    } else if (process.platform !== 'win32' && child.pid) {
      try {
        process.kill(-child.pid, 'SIGKILL');
      } catch {
        // process group already empty (ESRCH)
      }
    }
  }, 3000).unref();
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

function containsNulDeep(val) {
  if (typeof val === 'string') return val.includes('\u0000');
  if (Array.isArray(val)) return val.some(containsNulDeep);
  if (val && typeof val === 'object') {
    for (const [k, v] of Object.entries(val)) {
      if (k.includes('\u0000') || containsNulDeep(v)) return true;
    }
  }
  return false;
}

function assertNoNulArgs(args) {
  for (const arg of args) {
    if (String(arg).includes('\u0000')) {
      throw new Error('命令行参数包含非法 NUL 空字节，已拒绝执行');
    }
  }
}

function spawnPythonScript(scriptFilename, args, timeoutMs = 60_000, stdinText = null) {
  if (
    typeof scriptFilename !== 'string' ||
    !scriptFilename.endsWith('.py') ||
    /[\\/]/.test(scriptFilename) ||
    scriptFilename.includes('..') ||
    scriptFilename.includes('\u0000')
  ) {
    throw new Error(`非法的脚本文件名: ${String(scriptFilename)}`);
  }
  const scriptPath = path.join(__dirname, scriptFilename);
  const scriptLabel = SCRIPT_LABELS[scriptFilename] || `后端脚本 (${scriptFilename})`;
  assertNoNulArgs(args);
  return new Promise((resolve, reject) => {
    const child = spawn(PYTHON_BIN, [scriptPath, ...args], {
      windowsHide: true,
      detached: process.platform !== 'win32',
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
      finish(new Error(`${scriptLabel}超时（>${Math.round(timeoutMs / 1000)} 秒）`));
    }, timeoutMs);

    child.stdout.on('data', (chunk) => {
      stdoutBytes += chunk.length;
      if (stdoutBytes > MAX_OUTPUT_BYTES) {
        overflowed = true;
        killChildTree(child);
        finish(new Error(`${scriptLabel}返回数据超过 16MB 上限`));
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
        finish(new Error(stderr || `${scriptFilename} exited with code ${code ?? signal ?? 'unknown'}`));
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

function spawnDispatcherOnce(args, timeoutMs = 240_000, stdinText = null) {
  return spawnPythonScript(path.basename(DISPATCHER), args, timeoutMs, stdinText);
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
          description: '1 至 4 个并发子任务列表（macOS 任务模式支持多个彼此独立、无父子包含关系的已授权本地文件夹 folder 并发，相同或重叠目录会被自动拦截防写冲突）。',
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
                description: '可选：仅 macOS 任务模式要挂载的已授权本地文件夹绝对路径或名称（如 ~/Documents/MyProject 或 Documents；传入时自动切至 task 模式，多任务并发时各任务目录须互不重叠）',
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
          description: '可选全局本地文件夹绝对路径或名称（仅 macOS 任务模式支持，须已授权于 Gemini.app 文件夹列表；若单批包含多任务请改在各任务内分别指定互不重叠的 folder，Windows 请改用 repo_dir）。',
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
  {
    name: 'gemini_desktop_slot',
    description:
      '管理内置固态盘上的常驻四槽位工作区（~/gemini-slots/slot-1..4）：初始化目录（保留目录索引节点不失效授权）、查询状态、原子租借（支持代码工作树/沙盒克隆 git 模式与产品工作包 pack 模式）、绑定批次与会话编号、安全回收分支/补丁或产出文件（自动拦截敏感文件并放行 .env.example/.env.sample/.env.template）以及释放归还空闲槽位；不争抢桌面界面锁。',
    inputSchema: {
      type: 'object',
      properties: {
        action: {
          type: 'string',
          enum: ['init', 'status', 'acquire', 'bind', 'harvest', 'release'],
          description: '槽位操作动作：init（初始化）/ status（查状态）/ acquire（原子借出）/ bind（绑定任务编号）/ harvest（安全回收）/ release（清理归还）。',
        },
        slot: {
          type: 'string',
          description: '可选：槽位编号（slot-1..slot-4）或租约编号（lease_id）；bind / harvest / release 必填。',
        },
        count: {
          type: 'integer',
          minimum: 1,
          maximum: 8,
          description: '可选（仅 init）：常驻槽位数量，默认 4。',
        },
        slots_root: {
          type: 'string',
          description: '可选：覆盖默认槽位根目录（默认读取 GEMINI_SLOTS_ROOT 或 ~/gemini-slots）。',
        },
        mode: {
          type: 'string',
          enum: ['git', 'pack'],
          description: '仅 acquire 必填：git（代码仓库工作区 slot-k/workspace）或 pack（产品文档工作包 slot-k/pack）。',
        },
        git_strategy: {
          type: 'string',
          enum: ['worktree', 'clone'],
          description: '可选（git 模式）：worktree（默认，独立分支工作树）或 clone（沙盒完全自包含 .git 克隆并在 harvest 时拉回源仓库分支）。',
        },
        owner: {
          type: 'string',
          description: '可选（acquire）：租借方标识，默认 antigravity。',
        },
        task_id: {
          type: 'string',
          description: '可选（acquire / bind）：外部任务编号。',
        },
        ttl_sec: {
          type: 'integer',
          minimum: 1,
          description: '可选（acquire）：租约有效期（秒），默认 3600。',
        },
        reclaim_expired: {
          type: 'boolean',
          description: '可选（acquire）：为 true 时自动回收已超期的过期租约槽位后再借出（默认 false）。',
        },
        source_repo: {
          type: 'string',
          description: '仅 acquire(mode=git) 必填：源 Git 仓库本地绝对路径。',
        },
        base_ref: {
          type: 'string',
          description: '可选（git 模式）：切分基准分支或提交引用，默认 HEAD。',
        },
        branch: {
          type: 'string',
          description: '可选（git 模式）：自定义隔离分支名，默认 gdd/slot-<k>-<lease_id>。',
        },
        brief: {
          type: 'string',
          description: '可选（pack 模式）：写入 pack/BRIEF.md 的正文内容。',
        },
        brief_file: {
          type: 'string',
          description: '可选（pack 模式）：作为 BRIEF.md 来源的本地 Markdown 文件路径。',
        },
        input_files: {
          type: 'array',
          items: { type: 'string' },
          description: '可选（pack 模式）：需安全拷贝进入 pack/inputs/ 的本地参考文件绝对路径数组。',
        },
        expected_outputs: {
          type: 'array',
          items: { type: 'string' },
          description: '可选（pack 模式）：记录到 pack/STATUS.json 的预期产出文件名列表。',
        },
        job_id: {
          type: 'string',
          description: '可选（bind）：关联的桌面端派单批次编号 job_id。',
        },
        conv_id: {
          type: 'string',
          description: '可选（bind）：关联的桌面端会话编号 conv_id。',
        },
        extend_ttl_sec: {
          type: 'integer',
          minimum: 1,
          description: '可选（bind）：续期租约 TTL（秒）。',
        },
        export_dir: {
          type: 'string',
          description: '可选（harvest）：额外导出一份 changes.patch 或 pack/outputs 文件的目标目录绝对路径。',
        },
        commit_message: {
          type: 'string',
          description: '可选（harvest, git 模式）：自动提交隔离分支时的提交说明。',
        },
        auto_commit: {
          type: 'boolean',
          description: '可选（harvest, git 模式）：是否自动将非敏感改动提交到隔离分支（默认 true）。',
        },
        create_patch: {
          type: 'boolean',
          description: '可选（harvest, git 模式）：是否生成 unified diff 补丁文件 changes.patch（默认 true）。',
        },
        force: {
          type: 'boolean',
          description: '可选（release）：是否强制释放尚未 harvest 的活动租约（默认 false）。',
        },
        delete_branch: {
          type: 'boolean',
          description: '可选（release, git 模式）：释放时是否一并删除源仓库中已回收的隔离分支（默认 false，默认保留分支）。',
        },
      },
      required: ['action'],
    },
  },
  {
    name: 'gemini_desktop_factory',
    description:
      '控制四槽位自治工坊异步质检与自动返工调度器（factory_scheduler.py）：支持批量入队（enqueue）、单步受限推进与本地质检/1轮自动返工（tick）、队列与任务状态查询（status）、任务取消（cancel）、并发/错峰/返工配置读写（config）、刷新静态监控看板或按需挂载至可选本地预览服务 agy-html-preview（默认端口 18890，dashboard）以及 M2 沙盒闭环烟测（smoke_m2）；独立于桌面界面串行队列，不争抢前端 UI 锁。',
    inputSchema: {
      type: 'object',
      properties: {
        action: {
          type: 'string',
          enum: ['enqueue', 'tick', 'status', 'cancel', 'config', 'dashboard', 'smoke_m2'],
          description:
            '工坊调度操作动作：enqueue（入队）/ tick（单步推进调度与质检）/ status（查看状态）/ cancel（取消任务）/ config（读写配置）/ dashboard（刷新静态看板或可选挂载本地预览服务）/ smoke_m2（M2 闭环烟测）。',
        },
        tasks: {
          type: 'array',
          description: '可选（enqueue）：批量入队任务对象数组；若仅单笔入队也可直接在顶层传 prompt 等字段。',
          items: {
            type: 'object',
            properties: {
              task_id: { type: 'string', description: '可选：自定义任务编号（task_id），留空自动生成。' },
              title: { type: 'string', description: '任务简短中文标题。' },
              prompt: { type: 'string', description: '自包含任务提示词（必填）。' },
              engine: {
                type: 'string',
                enum: ['auto', 'desktop', 'api'],
                description: '执行引擎选择：auto（自动双引擎分流）/ desktop（固定桌面四槽位）/ api（固定官方接口池）。',
              },
              kind: {
                type: 'string',
                description: '可选：任务类型标识（如 api_batch / multimodal / deep_research / quick_draft）。',
              },
              command: {
                type: 'string',
                description: '可选（接口池任务）：官方接口子命令（generate / analyze / image / deep_research / agent）。',
              },
              desktop_mode: {
                type: 'string',
                enum: ['ask', 'task', 'current'],
                description: '可选（桌面任务）：桌面端模式覆盖。',
              },
              model: { type: 'string', description: '可选：目标模型名称（桌面端默认 carbon，接口池默认 gemini-4-hydrogen）。' },
              slot_mode: {
                type: 'string',
                enum: ['git', 'pack', 'none'],
                description: '可选：槽位工作模式（git 代码槽位 / pack 产品工作包 / none 不借槽位）。',
              },
              preferred_slot: { type: 'string', description: '可选：指定优先槽位编号（如 slot-1）。' },
              source_repo: { type: 'string', description: '可选（git 模式）：源 Git 代码仓库绝对路径。' },
              base_ref: { type: 'string', description: '可选（git 模式）：切分基准分支或提交引用，默认 HEAD。' },
              branch: { type: 'string', description: '可选（git 模式）：自定义隔离分支名。' },
              git_strategy: {
                type: 'string',
                enum: ['clone', 'worktree'],
                description: '可选（git 模式）：代码隔离策略，默认 clone（兼容 macOS 默认沙盒内 git_diff_summary）；可选 worktree。',
              },
              folder: { type: 'string', description: '可选：已授权本地文件夹绝对路径。' },
              brief: { type: 'string', description: '可选（pack 模式）：写入 BRIEF.md 的正文内容。' },
              brief_file: { type: 'string', description: '可选（pack 模式）：作为 BRIEF.md 来源的本地 Markdown 路径。' },
              input_files: {
                type: 'array',
                items: { type: 'string' },
                description: '可选：输入参考文件绝对路径列表（自动执行敏感路径安全拦截）。',
              },
              expected_outputs: {
                type: 'array',
                items: { type: 'string' },
                description: '可选（pack 模式）：预期产出文件名列表。',
              },
              qc: {
                anyOf: [{ type: 'string' }, { type: 'object' }],
                description: '可选：本地质检配置（code_test / html_check / ai_tone / none 或含 command/target_file/max_a_hits/max_b_hits 的对象）。',
              },
              max_rework: {
                type: 'integer',
                minimum: 0,
                maximum: 3,
                description: '可选：单任务最大自动返工轮次（默认 1）。',
              },
              output_file: { type: 'string', description: '可选：结果输出文件绝对路径。' },
              system: { type: 'string', description: '可选（接口池任务）：系统指令。' },
              agent: { type: 'string', description: '可选（deep_research / agent 任务）：托管智能体标识。' },
            },
            required: ['prompt'],
          },
        },
        title: { type: 'string', description: '可选（enqueue 单笔简写或 dashboard 自定义看板标题）。' },
        prompt: { type: 'string', description: '可选（enqueue 单笔简写）：任务提示词正文。' },
        engine: {
          type: 'string',
          enum: ['auto', 'desktop', 'api'],
          description: '可选（enqueue 单笔简写）：执行引擎。',
        },
        model: { type: 'string', description: '可选（enqueue 单笔简写或 smoke_m2）：目标模型。' },
        slot_mode: {
          type: 'string',
          enum: ['git', 'pack', 'none'],
          description: '可选（enqueue 单笔简写）：槽位工作模式。',
        },
        source_repo: { type: 'string', description: '可选（enqueue 单笔简写）：源 Git 仓库路径。' },
        git_strategy: {
          type: 'string',
          enum: ['clone', 'worktree'],
          description: '可选（enqueue 单笔简写或 smoke_m2）：代码隔离策略，默认 clone。',
        },
        qc: {
          anyOf: [{ type: 'string' }, { type: 'object' }],
          description: '可选（enqueue 单笔简写）：本地质检配置。',
        },
        output_file: { type: 'string', description: '可选（enqueue 单笔简写）：输出文件绝对路径。' },
        max_wait_sec: {
          type: 'number',
          minimum: 0,
          maximum: 120,
          description: '可选（tick）：本轮桌面端轮询的最大等待秒数（MCP 调用封顶 120 秒以匹配客户端 RPC 预算；长时间值守请使用 CLI daemon）。',
        },
        check_api: {
          type: 'boolean',
          description: '可选（tick / dashboard）：是否执行官方接口池鉴权探针（默认 true）。',
        },
        task_id: {
          type: 'string',
          description: '可选（status 查单笔 / cancel 必填）：目标任务编号（task_id）。',
        },
        include_archived: {
          type: 'boolean',
          description: '可选（status）：是否包含已归档的终态任务（completed / failed / cancelled，默认 false）。',
        },
        force_release_slot: {
          type: 'boolean',
          description: '可选（cancel）：取消时是否同时强制释放该任务租用的槽位（默认 false）。',
        },
        concurrency: {
          type: 'integer',
          minimum: 1,
          maximum: 4,
          description: '可选（config）：桌面端并发上限（1～4，推荐 2～3，硬上限 4）。',
        },
        stagger_sec: {
          type: 'number',
          minimum: 0,
          description: '可选（config）：相邻两次桌面端启动的错峰间隔秒数（默认 12）。',
        },
        desktop_wait_slice_sec: {
          type: 'number',
          minimum: 1,
          maximum: 180,
          description: '可选（config）：单次 tick 轮询桌面端任务的等待切片秒数（默认 45）。',
        },
        max_rework: {
          type: 'integer',
          minimum: 0,
          maximum: 3,
          description: '可选（config / enqueue 单笔简写）：最大自动返工轮次（默认 1）。',
        },
        qc_timeout_sec: {
          type: 'number',
          minimum: 5,
          maximum: 600,
          description: '可选（config）：本地质检命令超时秒数（默认 120）。',
        },
        api_timeout_sec: {
          type: 'number',
          minimum: 5,
          maximum: 600,
          description: '可选（config）：官方接口池执行超时秒数（默认 180）。',
        },
        default_desktop_model: {
          type: 'string',
          description: '可选（config）：桌面端默认模型名称（默认 carbon）。',
        },
        default_api_model: {
          type: 'string',
          description: '可选（config）：官方接口池默认模型名称（默认 gemini-4-hydrogen）。',
        },
        mount: {
          type: 'boolean',
          description: '可选（dashboard）：为 true 时渲染静态看板并尝试挂载至可选本地预览服务 agy-html-preview（默认端口 18890；未安装时自动降级返回本地文件路径与预览指引，默认 false 仅刷新状态 JSON）。',
        },
        alias: {
          type: 'string',
          description: '可选（dashboard）：可选本地预览服务 agy-html-preview（默认端口 18890）挂载别名（默认 gemini-factory）。',
        },
        repo: {
          type: 'string',
          description: '可选（smoke_m2）：已有 Git 仓库路径；省略时自动创建一次性临时烟测仓库。',
        },
        slot: {
          type: 'string',
          description: '可选（smoke_m2）：目标槽位编号（默认 slot-1）。',
        },
        timeout_sec: {
          type: 'number',
          minimum: 1,
          maximum: 135,
          description: '可选（smoke_m2 实跑模式）：总等待超时秒数（默认 120，MCP 封顶 135 秒以匹配客户端 RPC 预算）。',
        },
        dry_run: {
          type: 'boolean',
          description: '可选（smoke_m2）：为 true 时仅演练仓库建槽、质检计划、回收与释放，不调用桌面端 Gemini（默认 false）。',
        },
        slots_root: {
          type: 'string',
          description: '可选：覆盖默认槽位根目录（GEMINI_SLOTS_ROOT）。',
        },
        state_root: {
          type: 'string',
          description: '可选：覆盖默认插件状态根目录（GEMINI_DESKTOP_DISPATCH_HOME）。',
        },
      },
      required: ['action'],
    },
  },
  {
    name: 'gemini_api_run',
    description:
      '直接调用 Gemini 官方接口池路由与执行器（api_pool.py / gemini-api）：支持安装与鉴权检测（status）、无界面直跑生成/多模态分析/生图/深度研究（run，提示词经标准输入直传）、近 N 天脱敏用量账本统计（usage）及双引擎分流试算（route）；完全不经过桌面端界面锁（ui.lock / runQueue），零锁争抢且自动拦截密钥路径。',
    inputSchema: {
      type: 'object',
      properties: {
        action: {
          type: 'string',
          enum: ['status', 'run', 'usage', 'route'],
          description: '官方接口池操作动作：status（检测安装与鉴权）/ run（执行接口任务）/ usage（统计脱敏调用账本）/ route（试算双引擎路由决策）。',
        },
        prompt: {
          type: 'string',
          description: '仅 run 使用：提示词正文（经标准输入 --prompt-stdin 直传，支持任意长度与短横线开头内容）。',
        },
        model: {
          type: 'string',
          description: '可选（run）：官方接口模型名称（默认 gemini-4-hydrogen；生图默认 gemini-nano-banana-2.1）。',
        },
        command: {
          type: 'string',
          enum: ['generate', 'analyze', 'image', 'deep_research', 'agent'],
          description: '可选（run / route）：接口子命令，默认 generate。',
        },
        system: {
          type: 'string',
          description: '可选（run）：系统指令（system prompt）。',
        },
        input_files: {
          type: 'array',
          items: { type: 'string' },
          description: '可选（run）：本地输入文件绝对路径、files/<id> 资源标识或 YouTube 链接数组（自动拦截 .env / .ssh / 密钥路径并放行 .env.example）。',
        },
        previous_interaction_id: {
          type: 'string',
          description: '可选（run）：续接上一轮接口对话的交互编号（previous_interaction_id）。',
        },
        output_file: {
          type: 'string',
          description: '可选（run）：将生成结果原子写入指定安全路径（禁止覆盖系统与 shell 启动配置）。',
        },
        timeout_sec: {
          type: 'number',
          minimum: 1,
          description: '可选（status / run）：子进程执行超时秒数（status 默认 15，run 默认 180）。',
        },
        dry_run: {
          type: 'boolean',
          description: '可选（run）：为 true 时仅构造并脱敏预览请求载荷，不发起真实网络调用、不污染用量账本（默认 false）。',
        },
        task_id: {
          type: 'string',
          description: '可选（run）：写入脱敏用量账本的关联任务编号（task_id）。',
        },
        agent: {
          type: 'string',
          description: '可选（run，deep_research / agent）：托管智能体标识。',
        },
        days: {
          type: 'integer',
          minimum: 0,
          description: '可选（usage）：统计最近天数（默认 7，0 表示全部历史）。',
        },
        recent: {
          type: 'integer',
          minimum: 0,
          description: '可选（usage）：返回最近脱敏记录条数（默认 10）。',
        },
        engine: {
          type: 'string',
          enum: ['auto', 'desktop', 'api'],
          description: '可选（route）：待评估的引擎偏好（默认 auto）。',
        },
        kind: {
          type: 'string',
          description: '可选（route）：任务类型（如 api_batch / multimodal / deep_research / quick_draft）。',
        },
        folder: {
          type: 'string',
          description: '可选（route）：本地挂载目录（非空时固定路由至桌面端 desktop）。',
        },
        slot_mode: {
          type: 'string',
          description: '可选（route）：槽位工作模式（git 或 pack 时固定路由至桌面端 desktop）。',
        },
        free_slots: {
          type: 'integer',
          minimum: 0,
          description: '可选（route）：当前桌面端空闲槽位数（默认 2）。',
        },
        api_authenticated: {
          type: 'boolean',
          description: '可选（route）：显式覆盖接口池鉴权状态布尔值；省略时实时探测本机 gemini-api 状态。',
        },
      },
      required: ['action'],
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

          const hasMacTaskFolder =
            process.platform !== 'win32' &&
            (Boolean(args.folder) ||
              args.mode === 'task' ||
              sanitizedTasks.some(
                (t) => t && typeof t === 'object' && (Boolean(t.folder) || Boolean(t.workspace_dir) || t.mode === 'task')
              ));
          const perTaskEstSubmit = process.platform === 'win32' ? 35 : hasMacTaskFolder ? 38 : 22;
          const estimatedSubmitSec = args.tasks.length * perTaskEstSubmit;
          const defaultBatchWait = Math.max(
            MIN_WAIT_SECONDS,
            Math.min(MAX_WAIT_SECONDS, CLIENT_RPC_BUDGET_SEC - estimatedSubmitSec)
          );
          const requestedWaitSec = clampWaitSeconds(args.wait_seconds, defaultBatchWait);
          const hardMarginSec = process.platform === 'win32' ? 95 : hasMacTaskFolder ? 90 : 75;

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

        if (name === 'gemini_desktop_slot') {
          const action = String(args.action || '').trim().toLowerCase();
          const validActions = new Set(['init', 'status', 'acquire', 'bind', 'harvest', 'release']);
          if (!validActions.has(action)) {
            sendToolError(id, `不支持的槽位操作 action: ${String(args.action || '')}`);
            return;
          }
          if (containsNulDeep(args)) {
            sendToolError(id, '参数包含非法 NUL 空字节，已拒绝执行');
            return;
          }
          const jsonPayload = JSON.stringify({ ...args, action });
          const res = await spawnPythonScript('slot_manager.py', ['--json-stdin'], 120_000, jsonPayload);
          sendToolResult(id, res);
          return;
        }

        if (name === 'gemini_desktop_factory') {
          const rawAction = String(args.action || '').trim().toLowerCase();
          const action = rawAction === 'smoke-m2' ? 'smoke_m2' : rawAction;
          const validActions = new Set(['enqueue', 'tick', 'status', 'cancel', 'config', 'dashboard', 'smoke_m2']);
          if (!validActions.has(action)) {
            sendToolError(id, `不支持的工坊调度操作 (action): ${String(args.action || '')}`);
            return;
          }
          if (containsNulDeep(args)) {
            sendToolError(id, '参数包含非法 NUL 空字节，已拒绝执行');
            return;
          }
          let timeoutMs = 120_000;
          const payloadObj = { ...args, action };
          if (action === 'tick') {
            let maxWaitSec = 60;
            if (args.max_wait_sec !== undefined && args.max_wait_sec !== null && args.max_wait_sec !== '') {
              const parsed = Number(args.max_wait_sec);
              if (!Number.isFinite(parsed) || parsed < 0) {
                sendToolError(id, `参数单步最大等待秒数 (max_wait_sec) 必须为非负数字，实际收到 ${String(args.max_wait_sec)}`);
                return;
              }
              maxWaitSec = Math.min(MAX_FACTORY_TICK_WAIT_SEC, parsed);
              payloadObj.max_wait_sec = maxWaitSec;
            }
            timeoutMs = Math.min(
              MAX_FACTORY_TICK_TIMEOUT_MS,
              Math.max(120_000, Math.round((maxWaitSec + 45) * 1000))
            );
          } else if (action === 'smoke_m2') {
            if (args.dry_run) {
              timeoutMs = 120_000;
            } else {
              let smokeTimeoutSec = 120;
              if (args.timeout_sec !== undefined && args.timeout_sec !== null && args.timeout_sec !== '') {
                const parsed = Number(args.timeout_sec);
                if (!Number.isFinite(parsed) || parsed <= 0) {
                  sendToolError(id, `参数烟测总超时秒数 (timeout_sec) 必须为正数，实际收到 ${String(args.timeout_sec)}`);
                  return;
                }
                smokeTimeoutSec = Math.min(MAX_SMOKE_M2_TIMEOUT_SEC, parsed);
              }
              payloadObj.timeout_sec = smokeTimeoutSec;
              timeoutMs = Math.min(
                MAX_SMOKE_M2_TIMEOUT_MS,
                Math.max(120_000, Math.round((smokeTimeoutSec + 30) * 1000))
              );
            }
          }
          const jsonPayload = JSON.stringify(payloadObj);
          const res = await spawnPythonScript('factory_scheduler.py', ['--json-stdin'], timeoutMs, jsonPayload);
          sendToolResult(id, res);
          return;
        }

        if (name === 'gemini_api_run') {
          const action = String(args.action || '').trim().toLowerCase();
          const validActions = new Set(['status', 'run', 'usage', 'route']);
          if (!validActions.has(action)) {
            sendToolError(id, `不支持的官方接口池操作 (action): ${String(args.action || '')}`);
            return;
          }
          if (containsNulDeep(args)) {
            sendToolError(id, '参数包含非法 NUL 空字节，已拒绝执行');
            return;
          }

          if (action === 'status') {
            const cliArgs = ['status'];
            const rawTimeout = args.timeout_sec !== undefined ? args.timeout_sec : args.timeout;
            let statusTimeoutSec = 15;
            if (rawTimeout !== undefined && rawTimeout !== null && rawTimeout !== '') {
              const parsed = Number(rawTimeout);
              if (!Number.isFinite(parsed) || parsed <= 0) {
                sendToolError(id, `参数检测超时秒数 (timeout_sec) 必须为正数，实际收到 ${String(rawTimeout)}`);
                return;
              }
              statusTimeoutSec = Math.min(300, parsed);
              cliArgs.push(`--timeout=${statusTimeoutSec}`);
            }
            const res = await spawnPythonScript(
              'api_pool.py',
              cliArgs,
              Math.max(45_000, Math.round((statusTimeoutSec + 30) * 1000))
            );
            sendToolResult(id, res);
            return;
          }

          if (action === 'usage') {
            const cliArgs = ['usage'];
            if (args.days !== undefined && args.days !== null && args.days !== '') {
              const parsedDays = Number(args.days);
              if (!Number.isInteger(parsedDays) || parsedDays < 0) {
                sendToolError(id, `参数统计天数 (days) 必须为非负整数，实际收到 ${String(args.days)}`);
                return;
              }
              cliArgs.push(`--days=${parsedDays}`);
            }
            const rawRecent = args.recent !== undefined ? args.recent : args.recent_limit;
            if (rawRecent !== undefined && rawRecent !== null && rawRecent !== '') {
              const parsedRecent = Number(rawRecent);
              if (!Number.isInteger(parsedRecent) || parsedRecent < 0) {
                sendToolError(id, `参数最近记录条数 (recent) 必须为非负整数，实际收到 ${String(rawRecent)}`);
                return;
              }
              cliArgs.push(`--recent=${parsedRecent}`);
            }
            const res = await spawnPythonScript('api_pool.py', cliArgs, 60_000);
            sendToolResult(id, res);
            return;
          }

          if (action === 'route') {
            const cliArgs = ['route'];
            if (args.engine !== undefined && args.engine !== null && String(args.engine).trim() !== '') {
              cliArgs.push(`--engine=${String(args.engine).trim()}`);
            }
            if (args.kind !== undefined && args.kind !== null && String(args.kind).trim() !== '') {
              cliArgs.push(`--kind=${String(args.kind).trim()}`);
            }
            if (args.command !== undefined && args.command !== null && String(args.command).trim() !== '') {
              cliArgs.push(`--command=${String(args.command).trim()}`);
            }
            if (args.folder !== undefined && args.folder !== null && String(args.folder).trim() !== '') {
              cliArgs.push(`--folder=${String(args.folder)}`);
            }
            if (args.slot_mode !== undefined && args.slot_mode !== null && String(args.slot_mode).trim() !== '') {
              cliArgs.push(`--slot-mode=${String(args.slot_mode).trim()}`);
            }
            const rawFreeSlots = args.free_slots !== undefined ? args.free_slots : args.free_desktop_slots;
            if (rawFreeSlots !== undefined && rawFreeSlots !== null && rawFreeSlots !== '') {
              const parsedSlots = Number(rawFreeSlots);
              if (!Number.isInteger(parsedSlots) || parsedSlots < 0) {
                sendToolError(id, `参数桌面空闲槽位数 (free_slots) 必须为非负整数，实际收到 ${String(rawFreeSlots)}`);
                return;
              }
              cliArgs.push(`--free-slots=${parsedSlots}`);
            }
            if (args.api_authenticated !== undefined && args.api_authenticated !== null && args.api_authenticated !== '') {
              if (typeof args.api_authenticated === 'boolean') {
                cliArgs.push(`--api-authenticated=${args.api_authenticated ? 'true' : 'false'}`);
              } else {
                cliArgs.push(`--api-authenticated=${String(args.api_authenticated).trim()}`);
              }
            }
            const res = await spawnPythonScript('api_pool.py', cliArgs, 60_000);
            sendToolResult(id, res);
            return;
          }

          // action === 'run'
          if (args.prompt !== undefined && args.prompt !== null && typeof args.prompt !== 'string') {
            sendToolError(id, `参数提示词 (prompt) 必须为字符串，实际收到 ${typeof args.prompt}`);
            return;
          }
          const cliArgs = ['run', '--prompt-stdin'];
          if (args.model !== undefined && args.model !== null && String(args.model).trim() !== '') {
            cliArgs.push(`--model=${String(args.model).trim()}`);
          }
          if (args.command !== undefined && args.command !== null && String(args.command).trim() !== '') {
            cliArgs.push(`--command=${String(args.command).trim()}`);
          }
          if (args.system !== undefined && args.system !== null && String(args.system) !== '') {
            cliArgs.push(`--system=${String(args.system)}`);
          }
          if (args.input_files !== undefined && args.input_files !== null) {
            if (!Array.isArray(args.input_files)) {
              sendToolError(id, `参数输入文件列表 (input_files) 必须为字符串数组，实际收到 ${typeof args.input_files}`);
              return;
            }
            for (let i = 0; i < args.input_files.length; i += 1) {
              const item = args.input_files[i];
              if (typeof item !== 'string' || !item.trim()) {
                sendToolError(id, `参数输入文件列表项 (input_files[${i}]) 必须为非空字符串`);
                return;
              }
              cliArgs.push(`--input=${item.trim()}`);
            }
          }
          if (
            args.previous_interaction_id !== undefined &&
            args.previous_interaction_id !== null &&
            String(args.previous_interaction_id).trim() !== ''
          ) {
            cliArgs.push(`--previous-interaction-id=${String(args.previous_interaction_id).trim()}`);
          }
          if (args.output_file !== undefined && args.output_file !== null && String(args.output_file).trim() !== '') {
            cliArgs.push(`--output-file=${String(args.output_file)}`);
          }
          let runTimeoutSec = 180;
          const rawRunTimeout = args.timeout_sec !== undefined ? args.timeout_sec : args.timeout;
          if (rawRunTimeout !== undefined && rawRunTimeout !== null && rawRunTimeout !== '') {
            const parsed = Number(rawRunTimeout);
            if (!Number.isFinite(parsed) || parsed <= 0) {
              sendToolError(id, `参数执行超时秒数 (timeout_sec) 必须为正数，实际收到 ${String(rawRunTimeout)}`);
              return;
            }
            runTimeoutSec = Math.min(3600, parsed);
            cliArgs.push(`--timeout=${runTimeoutSec}`);
          }
          if (args.dry_run) {
            cliArgs.push('--dry-run');
          }
          if (args.task_id !== undefined && args.task_id !== null && String(args.task_id).trim() !== '') {
            cliArgs.push(`--task-id=${String(args.task_id).trim()}`);
          }
          if (args.agent !== undefined && args.agent !== null && String(args.agent).trim() !== '') {
            cliArgs.push(`--agent=${String(args.agent).trim()}`);
          }
          const promptText = args.prompt === undefined || args.prompt === null ? '' : args.prompt;
          const timeoutMs = args.dry_run
            ? 60_000
            : Math.max(90_000, Math.round((runTimeoutSec + 60) * 1000));
          const res = await spawnPythonScript('api_pool.py', cliArgs, timeoutMs, promptText);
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
        const toolLabel = TOOL_LABELS[name] || `MCP 工具 (${String(name || 'unknown')})`;
        sendToolError(id, `${toolLabel}执行异常: ${toolErr?.message || String(toolErr)}`);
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

const inflightRequests = new Set();
const rl = readline.createInterface({ input: process.stdin, terminal: false });
rl.on('line', (line) => {
  const trimmed = line.trim();
  if (!trimmed || trimmed.startsWith('Content-Length:')) return;
  try {
    const parsed = JSON.parse(trimmed);
    const reqPromise = handleRequest(parsed)
      .catch((err) => {
        if (parsed && parsed.id !== undefined && parsed.id !== null) {
          sendRpc({
            jsonrpc: '2.0',
            id: parsed.id,
            error: { code: -32603, message: String(err?.message || err) },
          });
        }
      })
      .finally(() => {
        inflightRequests.delete(reqPromise);
      });
    inflightRequests.add(reqPromise);
  } catch {
    // Ignore malformed or non-JSON lines
  }
});

rl.on('close', () => {
  Promise.allSettled([runQueue, ...inflightRequests]).finally(() => process.exit(0));
});
