#!/usr/bin/env node
/**
 * Zero-dependency MCP Stdio Server v1.1 for `gemini-desktop-dispatch`.
 * Exposes:
 * - `gemini_desktop_batch` (with O(1) sidebar slicing, `context_files`, `output_file`,
 *    single-task ephemeral Temporary Chat default, and `keep_history`)
 * - `gemini_desktop_followup` (in-place 2nd+ turn follow-up on an existing `conv_id`)
 * - `gemini_desktop_wait`
 * - `gemini_desktop_doctor`
 */
import { execFile } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DISPATCHER = path.join(__dirname, 'dispatcher.py');

function resolvePythonBin() {
  if (process.env.PYTHON_BIN && fs.existsSync(process.env.PYTHON_BIN)) {
    return process.env.PYTHON_BIN;
  }
  if (process.platform === 'win32') {
    const localAppData = process.env.LOCALAPPDATA || '';
    if (localAppData) {
      const pyRoot = path.join(localAppData, 'Programs', 'Python');
      try {
        if (fs.existsSync(pyRoot)) {
          const dirs = fs
            .readdirSync(pyRoot)
            .filter((d) => /^Python3\d+/i.test(d))
            .sort()
            .reverse();
          for (const d of dirs) {
            const exe = path.join(pyRoot, d, 'python.exe');
            if (fs.existsSync(exe)) return exe;
          }
        }
      } catch {
        // ignore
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

function runDispatcher(args, timeoutMs = 300_000) {
  return new Promise((resolve, reject) => {
    execFile(
      PYTHON_BIN,
      [DISPATCHER, ...args],
      {
        timeout: timeoutMs,
        maxBuffer: 16 * 1024 * 1024,
        windowsHide: true,
        env: { ...process.env, PYTHONUTF8: '1', PYTHONIOENCODING: 'utf-8' },
      },
      (err, stdout, stderr) => {
        const trimmed = (stdout || '').trim();
        if (trimmed) {
          try {
            resolve(JSON.parse(trimmed));
            return;
          } catch {
            // fall through
          }
        }
        if (err) {
          reject(new Error(stderr?.trim() || err.message));
          return;
        }
        resolve({ ok: true, raw: trimmed });
      }
    );
  });
}

const TOOLS = [
  {
    name: 'gemini_desktop_batch',
    description:
      '将 1～4 个独立子任务后台无感并发委派给本机桌面端 Gemini.app（消耗独立对话池额度、零抢焦点、等待期零主控令牌损耗）。支持传入本地参考文件路径 context_files（由本地脚本直接读盘拼接，省去主控复述长文的令牌）与结果直接写盘路径 output_file；单笔任务默认走“临时对话”阅后即焚不弄脏侧边栏（若后续需二轮追问可设 keep_history=true）。',
    inputSchema: {
      type: 'object',
      properties: {
        tasks: {
          type: 'array',
          minItems: 1,
          maxItems: 4,
          description: '1 至 4 个并发子任务列表。',
          items: {
            type: 'object',
            properties: {
              title: { type: 'string', description: '子任务简短中文标题' },
              prompt: {
                type: 'string',
                description: '自包含任务要求（若有本地长文档请通过 context_files 传入路径，无需在 prompt 里全文粘贴）',
              },
              context_files: {
                type: 'array',
                description: '可选：需附带给桌面端阅读的本地文件路径列表（纯代码读盘拼接，严禁传凭据/密钥文件）',
                items: { type: 'string' },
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
                description: '可选：单笔任务是否保留在 Gemini.app 侧边栏以备后续追问（默认 false 走临时对话阅后即焚；多笔并发自动保留）',
              },
            },
            required: ['prompt'],
          },
        },
        keep_history: {
          type: 'boolean',
          description: '全局开关：为 true 时单笔任务也保留在侧边栏并返回可追问的 conv_id（默认 false）。',
        },
        wait_seconds: {
          type: 'integer',
          minimum: 15,
          maximum: 300,
          description: '本次调用在本地静默等待的最大秒数（默认 180 秒）。',
        },
      },
      required: ['tasks'],
    },
  },
  {
    name: 'gemini_desktop_followup',
    description:
      '在桌面端 Gemini.app 已有的会话编号 conv_id（如 sidebar.conversation.c_xxx）上直接原地发起二轮或多轮追问微调，无需重复发送前序长背景。',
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
        context_files: {
          type: 'array',
          description: '可选：本轮补充的本地参考文件路径列表',
          items: { type: 'string' },
        },
        output_file: {
          type: 'string',
          description: '可选：将追问后的新回复直接写入该本地文件路径',
        },
        return_full_text: {
          type: 'boolean',
          description: '可选：指定 output_file 时是否同时返回完整正文',
        },
        wait_seconds: {
          type: 'integer',
          minimum: 15,
          maximum: 300,
          description: '本地静默等待秒数（默认 180 秒）。',
        },
      },
      required: ['conv_id', 'prompt'],
    },
  },
  {
    name: 'gemini_desktop_wait',
    description: '继续在本地静默等待尚未收齐的桌面端 Gemini.app 批次任务（传入 job_id）。',
    inputSchema: {
      type: 'object',
      properties: {
        job_id: { type: 'string', description: '批次编号 job_id' },
        wait_seconds: {
          type: 'integer',
          minimum: 15,
          maximum: 300,
          description: '继续等待的最大秒数（默认 180 秒）。',
        },
      },
      required: ['job_id'],
    },
  },
  {
    name: 'gemini_desktop_doctor',
    description: '自检本机桌面端 Gemini.app 窗口状态、顶部定长切片耗时、无障碍权限、当前模型与焦点零抢占状态。',
    inputSchema: {
      type: 'object',
      properties: {},
    },
  },
];

function sendRpc(obj) {
  process.stdout.write(JSON.stringify(obj) + '\n');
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
          serverInfo: { name: 'gemini-desktop-dispatch', version: '1.1.0' },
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
      const args = params?.arguments || {};

      if (name === 'gemini_desktop_doctor') {
        const res = await runDispatcher(['doctor'], 45_000);
        sendRpc({
          jsonrpc: '2.0',
          id,
          result: {
            content: [{ type: 'text', text: JSON.stringify(res, null, 2) }],
            ...(res.ok === false ? { isError: true } : {}),
          },
        });
        return;
      }

      if (name === 'gemini_desktop_batch') {
        const waitSec = Math.min(300, Math.max(15, Number(args.wait_seconds) || 180));
        const cliArgs = [
          'run',
          '--tasks-json',
          JSON.stringify(args.tasks || []),
          '--timeout',
          String(waitSec),
        ];
        if (args.keep_history) cliArgs.push('--keep-history');
        const res = await runDispatcher(cliArgs, (waitSec + 120) * 1000);
        sendRpc({
          jsonrpc: '2.0',
          id,
          result: {
            content: [{ type: 'text', text: JSON.stringify(res, null, 2) }],
            ...(res.ok === false ? { isError: true } : {}),
          },
        });
        return;
      }

      if (name === 'gemini_desktop_followup') {
        const waitSec = Math.min(300, Math.max(15, Number(args.wait_seconds) || 180));
        const singleTask = [
          {
            title: '二轮追问微调',
            conv_id: String(args.conv_id || ''),
            prompt: String(args.prompt || ''),
            ...(args.context_files ? { context_files: args.context_files } : {}),
            ...(args.output_file ? { output_file: args.output_file } : {}),
            ...(args.return_full_text !== undefined ? { return_full_text: args.return_full_text } : {}),
          },
        ];
        const res = await runDispatcher(
          ['run', '--tasks-json', JSON.stringify(singleTask), '--timeout', String(waitSec)],
          (waitSec + 90) * 1000
        );
        sendRpc({
          jsonrpc: '2.0',
          id,
          result: {
            content: [{ type: 'text', text: JSON.stringify(res, null, 2) }],
            ...(res.ok === false ? { isError: true } : {}),
          },
        });
        return;
      }

      if (name === 'gemini_desktop_wait') {
        const waitSec = Math.min(300, Math.max(15, Number(args.wait_seconds) || 180));
        const res = await runDispatcher(
          ['wait', '--job-id', String(args.job_id || ''), '--timeout', String(waitSec)],
          (waitSec + 90) * 1000
        );
        sendRpc({
          jsonrpc: '2.0',
          id,
          result: {
            content: [{ type: 'text', text: JSON.stringify(res, null, 2) }],
            ...(res.ok === false ? { isError: true } : {}),
          },
        });
        return;
      }

      sendRpc({
        jsonrpc: '2.0',
        id,
        error: { code: -32601, message: `Unknown tool: ${name}` },
      });
      return;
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
      result: {
        content: [{ type: 'text', text: `桌面端 Gemini 派单执行异常: ${err?.message || String(err)}` }],
        isError: true,
      },
    });
  }
}

const rl = readline.createInterface({ input: process.stdin, terminal: false });
rl.on('line', (line) => {
  const trimmed = line.trim();
  if (!trimmed || trimmed.startsWith('Content-Length:')) return;
  try {
    handleRequest(JSON.parse(trimmed));
  } catch {
    // Ignore non-JSON lines
  }
});
