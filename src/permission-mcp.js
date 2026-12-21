#!/usr/bin/env node
// Claude Code の --permission-prompt-tool から呼ばれる、最小構成の MCP サーバー（stdio）。
// 許可を求められたらアプリ本体（127.0.0.1 の HTTP）に問い合わせ、ユーザーがカード上で
// 「許可 / 拒否」を押すまで待ってから結果を返す。npm の依存はない。
// 言語は renderer/i18n.js（パッケージ時は permission-mcp.js と一緒に asar の外へ出す）。
const http = require('http');
const fs = require('fs');
const I18n = require('../renderer/i18n');
const { tr } = I18n;

// 接続先（ポート・トークン・カード・言語）。ふつうは env で受け取る。
// WSL の中の claude から Windows のアプリを呼ぶと env（WSLENV）が届かないことがあるので、
// env に無いときは、引数で渡された MCP の設定ファイル（mcpServers.agent_kanban.env）から読む
function loadSettings(env = process.env, argv = process.argv) {
  let fromFile = {};
  if (!env.KANBAN_PORT || !env.KANBAN_TOKEN || !env.KANBAN_LANGUAGE || !env.KANBAN_VERIFY || !env.KANBAN_E2E) {
    const file = (argv || []).slice(2).find((a) => typeof a === 'string' && /\.json$/i.test(a));
    if (file) {
      try {
        const conf = JSON.parse(fs.readFileSync(file, 'utf8'));
        const servers = (conf && conf.mcpServers) || {};
        const s = servers.agent_kanban || Object.values(servers)[0] || {};
        fromFile = s.env || {};
      } catch {
        fromFile = {};
      }
    }
  }
  const pick = (k) => env[k] || fromFile[k] || '';
  const out = { port: Number(pick('KANBAN_PORT')), token: pick('KANBAN_TOKEN'), card: pick('KANBAN_CARD'), language: pick('KANBAN_LANGUAGE') };
  // 画面での動作確認（browser_* のツール）を使えるタスクだけ '1'
  if (pick('KANBAN_VERIFY') === '1') out.verify = true;
  // e2e テストのコマンドを動かすツール（e2e_run）を使えるタスクだけ '1'
  if (pick('KANBAN_E2E') === '1') out.e2e = true;
  return out;
}

let PORT = NaN;
let TOKEN = '';
let CARD = '';
let VERIFY = false;
let E2E = false;

const TOOL = {
  name: 'approve',
  description: 'Ask the human operator on the Worktree Kanban board to approve or deny a tool call.',
  inputSchema: {
    type: 'object',
    properties: {
      tool_name: { type: 'string' },
      input: { type: 'object' },
      tool_use_id: { type: 'string' },
    },
    required: ['tool_name', 'input'],
  },
};

// 画面での動作確認のツール（アプリの src/agent-verify.js が、内蔵ブラウザと同じ Chromium で操作して録画する）
const TARGET = {
  ref: { type: 'string', description: 'Element ref number from browser_snapshot (most reliable)' },
  text: { type: 'string', description: 'Visible text of the element (button / link label, input label or placeholder)' },
  selector: { type: 'string', description: 'CSS selector of the element' },
};
const SHOT = { screenshot: { type: 'boolean', description: 'Also return a screenshot' } };
const VERIFY_TOOLS = [
  {
    name: 'browser_open',
    description: "Open a page of this task's dev server in Worktree Kanban's built-in browser (headless Chromium) to check your change by actually using it. Starts the recording; every action is recorded and saved to the task card as a GIF. If the dev server is not running, the app starts it with the project's run script. Call browser_finish when you are done.",
    inputSchema: { type: 'object', properties: { path: { type: 'string', description: 'Path on the dev server, e.g. / or /settings (default /)' }, url: { type: 'string', description: "Full URL on this task's dev server ports (localhost only), instead of path" }, ...SHOT } },
  },
  {
    name: 'browser_snapshot',
    description: 'See the current page: a screenshot, the visible text, page errors, and the interactive elements with ref numbers to use in browser_click / browser_type.',
    inputSchema: { type: 'object', properties: { screenshot: { type: 'boolean', description: 'Include a screenshot (default true)' } } },
  },
  {
    name: 'browser_click',
    description: 'Click an element with a real mouse click. Give ref (from browser_snapshot), text, or selector.',
    inputSchema: { type: 'object', properties: { ...TARGET, ...SHOT } },
  },
  {
    name: 'browser_type',
    description: 'Type text into an input, textarea or contenteditable element (replaces its content). Set submit to press Enter afterwards.',
    inputSchema: { type: 'object', properties: { ...TARGET, value: { type: 'string', description: 'Text to type' }, submit: { type: 'boolean', description: 'Press Enter after typing' }, ...SHOT }, required: ['value'] },
  },
  {
    name: 'browser_press',
    description: 'Press a key on the focused element: Enter, Tab, Escape, Backspace, Delete, Space, ArrowUp/Down/Left/Right, Home, End, PageUp, PageDown, or a single character.',
    inputSchema: { type: 'object', properties: { key: { type: 'string' }, ...SHOT }, required: ['key'] },
  },
  {
    name: 'browser_scroll',
    description: 'Scroll the page. Positive dy scrolls down.',
    inputSchema: { type: 'object', properties: { dy: { type: 'number', description: 'Pixels (default 600)' }, ...SHOT } },
  },
  {
    name: 'browser_wait',
    description: 'Wait until a text appears on the page (fails after timeout_ms, default 10000), or just wait timeout_ms when no text is given.',
    inputSchema: { type: 'object', properties: { text: { type: 'string' }, timeout_ms: { type: 'number' }, ...SHOT } },
  },
  {
    name: 'browser_login',
    description: "Log in as one of the project's test users (registered in Worktree Kanban's settings). The app types the login ID and the password into the login form and submits it; you never see the password. Give the user's name or ID. Set path to open the login page first (otherwise the current page must have the login form).",
    inputSchema: { type: 'object', properties: { user: { type: 'string', description: "Test user's name or ID (from the task instructions)" }, path: { type: 'string', description: 'Login page path on the dev server, e.g. /login (optional)' }, username_selector: { type: 'string', description: 'CSS selector of the login ID field, when it cannot be found automatically' }, password_selector: { type: 'string', description: 'CSS selector of the password field, when it cannot be found automatically' }, ...SHOT }, required: ['user'] },
  },
  {
    name: 'browser_finish',
    description: 'Finish the check: close the browser and save the recording (GIF) with your verdict to the task card. Always call this at the end.',
    inputSchema: { type: 'object', properties: { passed: { type: 'boolean', description: 'true if the feature worked as expected, false if you found a problem' }, summary: { type: 'string', description: 'What you checked and what happened, in 1-3 sentences, in the language of the task' } }, required: ['passed', 'summary'] },
  },
];

// e2e テストのコマンド（プロジェクトの設定）を動かすツール。テスト用ユーザーはアプリが環境変数 E2E_USERS で渡す
const E2E_TOOLS = [
  {
    name: 'e2e_run',
    description: "Run the project's e2e test command (configured in Worktree Kanban's settings) in this task's worktree. The app passes the test users, including their passwords, in the E2E_USERS environment variable (JSON array of {id, name, role, login, password, note}) and the task's ports in PORT / WORKTREE_KANBAN_PORT. Returns the exit code and the end of the output (passwords are masked).",
    inputSchema: { type: 'object', properties: {} },
  },
];

function post(path, payload) {
  return new Promise((resolve, reject) => {
    const body = JSON.stringify(payload);
    const req = http.request(
      {
        host: '127.0.0.1',
        port: PORT,
        path,
        method: 'POST',
        headers: { 'content-type': 'application/json', 'content-length': Buffer.byteLength(body), 'x-kanban-token': TOKEN },
      },
      (res) => {
        let data = '';
        res.setEncoding('utf8');
        res.on('data', (c) => (data += c));
        res.on('end', () => {
          try {
            resolve(JSON.parse(data));
          } catch {
            reject(new Error(`unexpected response (${res.statusCode})`));
          }
        });
      },
    );
    req.on('error', reject);
    req.end(body);
  });
}

async function callVerify(name, args) {
  try {
    // e2e_run は名前のまま送る（アプリが e2e テストのコマンドを動かす）
    const r = await post('/verify', { cardId: CARD, action: name.startsWith('browser_') ? name.replace(/^browser_/, '') : name, args: args || {} });
    if (r && r.error) return { content: [{ type: 'text', text: r.error }], isError: true };
    const content = [{ type: 'text', text: String((r && r.text) || '') }];
    if (r && r.image) content.push({ type: 'image', data: r.image, mimeType: 'image/png' });
    return { content };
  } catch (err) {
    return { content: [{ type: 'text', text: tr('Worktree Kanban に接続できませんでした: {message}', { message: err.message }) }], isError: true };
  }
}

function send(msg) {
  process.stdout.write(`${JSON.stringify(msg)}\n`);
}

function ask(args) {
  return new Promise((resolve, reject) => {
    const body = JSON.stringify({
      cardId: CARD,
      toolName: args.tool_name,
      input: args.input || {},
      toolUseId: args.tool_use_id,
    });
    const req = http.request(
      {
        host: '127.0.0.1',
        port: PORT,
        path: '/permission',
        method: 'POST',
        headers: {
          'content-type': 'application/json',
          'content-length': Buffer.byteLength(body),
          'x-kanban-token': TOKEN,
        },
      },
      (res) => {
        let data = '';
        res.setEncoding('utf8');
        res.on('data', (c) => (data += c));
        res.on('end', () => {
          try {
            resolve(JSON.parse(data));
          } catch {
            reject(new Error(`unexpected response (${res.statusCode})`));
          }
        });
      },
    );
    req.on('error', reject);
    req.end(body);
  });
}

async function handle(msg) {
  const { id, method, params } = msg;
  if (method === 'initialize') {
    return send({
      jsonrpc: '2.0',
      id,
      result: {
        protocolVersion: (params && params.protocolVersion) || '2024-11-05',
        capabilities: { tools: {} },
        serverInfo: { name: 'worktree-kanban', version: '0.1.0' },
      },
    });
  }
  if (method === 'tools/list') return send({ jsonrpc: '2.0', id, result: { tools: [TOOL, ...(VERIFY ? VERIFY_TOOLS : []), ...(E2E ? E2E_TOOLS : [])] } });
  if (method === 'ping') return send({ jsonrpc: '2.0', id, result: {} });
  if (method === 'tools/call') {
    const name = params && params.name;
    if (VERIFY && typeof name === 'string' && VERIFY_TOOLS.some((t) => t.name === name)) return send({ jsonrpc: '2.0', id, result: await callVerify(name, params.arguments) });
    if (E2E && typeof name === 'string' && E2E_TOOLS.some((t) => t.name === name)) return send({ jsonrpc: '2.0', id, result: await callVerify(name, params.arguments) });
    let decision;
    try {
      decision = await ask((params && params.arguments) || {});
    } catch (err) {
      decision = { behavior: 'deny', message: tr('Worktree Kanban に接続できなかったため拒否しました: {message}', { message: err.message }) };
    }
    return send({ jsonrpc: '2.0', id, result: { content: [{ type: 'text', text: JSON.stringify(decision) }] } });
  }
  if (id !== undefined && id !== null) {
    send({ jsonrpc: '2.0', id, error: { code: -32601, message: `Method not found: ${method}` } });
  }
  // notifications/* は返事不要
}

let started = false;
function start() {
  if (started) return;
  started = true;
  const loaded = loadSettings();
  PORT = loaded.port;
  TOKEN = loaded.token;
  CARD = loaded.card;
  VERIFY = !!loaded.verify;
  E2E = !!loaded.e2e;
  // このプロセスの初期言語は日本語のままなので、アプリが渡した言語に合わせる
  I18n.setLanguage(loaded.language);
  let buf = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', (chunk) => {
    buf += chunk;
    let i;
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i).trim();
      buf = buf.slice(i + 1);
      if (!line) continue;
      let msg;
      try {
        msg = JSON.parse(line);
      } catch {
        continue;
      }
      handle(msg);
    }
  });
  process.stdin.on('end', () => process.exit(0));
}

module.exports = { start, loadSettings, VERIFY_TOOLS, E2E_TOOLS };

// claude から（ELECTRON_RUN_AS_NODE=1 か node で）直接起動されたとき
if (require.main === module) start();
