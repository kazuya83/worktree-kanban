// e2e テスト（タスクを作るときのチェック「e2e テストを自動で実行する」）とテスト用ユーザー
//
// - チェックを入れたタスク（c.e2e）では、エージェントへの指示に e2e の手順を添える（withE2eNote）。
//   ① 内蔵ブラウザでの確認（src/agent-verify.js の browser_* のツール。プロジェクトの agentVerify が OFF でも、このタスクだけ使える）
//   ② リポジトリの e2e テストのコマンド（プロジェクトの設定 e2eCommand。MCP の e2e_run でアプリが動かす）
//   何を確かめるかは、タスクの内容と変更からエージェントが決める（画面にも動きにも関係しない変更なら、理由を書いて飛ばす）
// - テスト用ユーザーは、プロジェクトの設定 e2eUsers（名前・役割・ログイン ID・説明。パスワードは持たない）。
//   パスワードは secrets（OS の安全な保存先で暗号化）に、プロジェクトとユーザーごとの名前で入れる。
//   画面・エージェントの指示・ログには出さない。使うのは、アプリが入れる browser_login と、
//   e2e_run で動かすコマンドの環境変数 E2E_USERS（JSON）だけ。出力に出たパスワードは伏せてから返す
// - 設定の文章（「管理者 admin@example.com / pass1、…」）を AI に一覧にしてもらう（convertUsers）。
//   ログイン ID・パスワードらしい部分は、AI に送る前に印（⟦1⟧ など）に置き換え、返ってきた一覧で元に戻す
const crypto = require('crypto');
const { tr } = require('../renderer/i18n');
const { cleanScript, startScript, appendOutput } = require('./worktree-scripts');

const MAX_USERS = 20;
const MAX_FIELD = 200;
const MAX_NOTE = 500;
const MAX_PASSWORD = 1000;
const MAX_TEXT = 8000; // AI に一覧にしてもらう文章の長さの上限
const RUN_TIMEOUT_MS = 30 * 60 * 1000; // e2e テストのコマンドの上限
const MAX_OUTPUT = 20000; // エージェントに返す出力（後ろの分）

const passwordSecret = (repoPath, id) => `e2e.password:${repoPath}:${id}`;

const str = (v, max) =>
  String(v == null ? '' : v)
    .replace(/[\r\n\t]+/g, ' ')
    .trim()
    .slice(0, max);

// ---------- ユーザーの一覧 ----------

function newId() {
  return crypto.randomBytes(4).toString('hex');
}

function cleanId(v) {
  const s = String(v || '').replace(/[^a-zA-Z0-9_-]/g, '').slice(0, 32);
  return s;
}

// 保存する形にそろえる（パスワードは持たない）。名前もログイン ID もないものは外す
function cleanUsers(list) {
  const out = [];
  const ids = new Set();
  for (const u of Array.isArray(list) ? list : []) {
    if (!u || typeof u !== 'object') continue;
    const name = str(u.name, MAX_FIELD);
    const login = str(u.login, MAX_FIELD);
    if (!name && !login) continue;
    // ID がなければ、名前とログイン ID から決める（読み直すたびに変わらないように。パスワードはこの ID で保存する）
    let id = cleanId(u.id) || `u${crypto.createHash('sha1').update(`${name}\n${login}`).digest('hex').slice(0, 8)}`;
    while (ids.has(id)) id = newId();
    ids.add(id);
    out.push({ id, name: name || login, role: str(u.role, MAX_FIELD), login, note: str(u.note, MAX_NOTE) });
    if (out.length >= MAX_USERS) break;
  }
  return out;
}

function cleanCommand(v) {
  return cleanScript(String(v == null ? '' : v).slice(0, 2000));
}

// ---------- 文章から一覧を作る（AI） ----------

// AI に送らない語（ログイン ID・パスワードらしいもの）を印に置き換える。
// ASCII の続き（空白・日本語で区切る）のうち、よく使う見出しの語（admin・password など）でないものを伏せる。
// 「PW:pass1」「id=foo」のような「見出し:値」は、見出しを残して値だけ伏せる
const KEYWORDS = new Set(
  'admin administrator user users username password passwords pass pw pwd passwd email e-mail mail login id account name role guest member members owner editor editors viewer viewers staff manager managers test tester general normal readonly read-only read only write super superuser root operator customer customers client and or with for the a an is of to as no'
    .split(' '),
);
const OPEN = '⟦';
const CLOSE = '⟧';

function maskCredentials(text) {
  const tokens = new Map();
  let n = 0;
  const masked = String(text || '').replace(/[!-~]+/g, (tok) => {
    let head = '';
    let body = tok;
    let tail = '';
    const kv = /^([A-Za-z-]+)([:=])(.+)$/.exec(body);
    if (kv && KEYWORDS.has(kv[1].toLowerCase())) {
      head = kv[1] + kv[2];
      body = kv[3];
    }
    // 文の区切りの記号は残す（「user1,」「(admin)」）
    const lead = /^[([{"'「]+/.exec(body);
    if (lead) {
      head += lead[0];
      body = body.slice(lead[0].length);
    }
    const trail = /[,;)\]}"'.]+$/.exec(body);
    if (trail && trail[0].length < body.length) {
      tail = trail[0];
      body = body.slice(0, -trail[0].length);
    }
    if (!body || /^[!-/:-@[-`{-~]+$/.test(body) || KEYWORDS.has(body.toLowerCase().replace(/[:=]$/, ''))) return head + body + tail;
    n++;
    const mark = `${OPEN}${n}${CLOSE}`;
    tokens.set(mark, body);
    return head + mark + tail;
  });
  return { text: masked, tokens };
}

function restore(v, tokens) {
  return String(v == null ? '' : v).replace(new RegExp(`${OPEN}\\d+${CLOSE}`, 'g'), (m) => (tokens.has(m) ? tokens.get(m) : m));
}

function buildUsersPrompt(maskedText) {
  return `Web アプリの e2e テストで使う「テスト用ユーザー」の説明を、決まった形の JSON に変換してください。
ファイルの変更・コマンドの実行はしないでください。リポジトリを調べる必要もありません。
質問はせず、足りないところは妥当に決めて、返事は JSON だけにしてください（説明の文やコードブロックの印は不要です）。

# 説明（ユーザーが書いた文章）
ログイン ID・パスワードらしい部分は ${OPEN}1${CLOSE} のような印に置き換えてあります。印は、そのまま（中身を推測せずに）値に入れてください。

${maskedText}

# 返事の形
{"users": [{"name": "画面に出す短い名前", "role": "役割（管理者・一般ユーザーなど）", "login": "ログイン ID（メールアドレスなど）", "password": "パスワード", "note": "このユーザーで確かめられること・権限・特徴（なければ空）"}]}
- 説明に出てくるユーザーを、すべて並べてください（${MAX_USERS} 人まで）
- name は説明の言葉から短く付けてください（例: 管理者、一般ユーザー、退会済みユーザー）
- 書かれていない項目は空の文字列にしてください`;
}

function parseUsersReply(text) {
  const s = String(text || '');
  const fenced = [...s.matchAll(/```[^\n]*\n([\s\S]*?)```/g)].map((m) => m[1]);
  const first = s.indexOf('{');
  const last = s.lastIndexOf('}');
  const whole = first >= 0 && last > first ? [s.slice(first, last + 1)] : [];
  for (const body of [...fenced, ...whole]) {
    try {
      const v = JSON.parse(body);
      if (v && typeof v === 'object' && Array.isArray(v.users)) return v.users;
      if (Array.isArray(v)) return v;
    } catch {
      /* 次の候補を見る */
    }
  }
  return null;
}

/**
 * 文章を AI にユーザーの一覧にしてもらう（保存はしない。設定の画面で確かめてから保存する）
 * @param {(prompt: string) => Promise<string>} ask
 * @returns {Promise<{ name, role, login, password, note }[]>}
 */
async function convertUsers(ask, text) {
  const src = String(text || '').trim().slice(0, MAX_TEXT);
  if (!src) throw new Error(tr('テスト用ユーザーの説明を書いてください'));
  const { text: masked, tokens } = maskCredentials(src);
  const reply = await ask(buildUsersPrompt(masked));
  const list = parseUsersReply(reply);
  if (!list) throw new Error(tr('AI の返事からユーザーの一覧を読み取れませんでした。書き方を変えて、もう一度試してください'));
  const out = [];
  for (const u of list) {
    if (!u || typeof u !== 'object') continue;
    const row = {
      name: str(restore(u.name, tokens), MAX_FIELD),
      role: str(restore(u.role, tokens), MAX_FIELD),
      login: str(restore(u.login, tokens), MAX_FIELD),
      password: String(restore(u.password, tokens) || '').trim().slice(0, MAX_PASSWORD),
      note: str(restore(u.note, tokens), MAX_NOTE),
    };
    if (!row.name && !row.login) continue;
    if (!row.name) row.name = row.login;
    out.push(row);
    if (out.length >= MAX_USERS) break;
  }
  if (!out.length) throw new Error(tr('説明からユーザーを見つけられませんでした'));
  return out;
}

// ---------- ユーザーとパスワード（プロジェクトごと） ----------

class E2eUsers {
  /** @param {{ store: object, secrets?: object|null }} p */
  constructor({ store, secrets = null }) {
    this.store = store;
    this.secrets = secrets;
  }

  users(repoPath) {
    if (!repoPath) return [];
    return cleanUsers(this.store.repoSettings(repoPath).e2eUsers);
  }

  hasPassword(repoPath, id) {
    try {
      return !!(this.secrets && this.secrets.has(passwordSecret(repoPath, id)));
    } catch {
      return false;
    }
  }

  password(repoPath, id) {
    if (!this.hasPassword(repoPath, id)) return '';
    return this.secrets.get(passwordSecret(repoPath, id));
  }

  // 画面に出す一覧（パスワードは出さない）
  state(repoPath) {
    let available = false;
    try {
      available = !!(this.secrets && this.secrets.available());
    } catch {
      available = false;
    }
    return { users: this.users(repoPath).map((u) => ({ ...u, hasPassword: this.hasPassword(repoPath, u.id) })), available };
  }

  /**
   * 一覧を保存する。rows: [{ id?, name, role, login, note, password?, clearPassword? }]
   * password が空なら、前のパスワードのまま（clearPassword なら消す）。一覧から外したユーザーのパスワードは消す
   */
  save(repoPath, rows) {
    if (!repoPath) throw new Error(tr('プロジェクトを開いてください'));
    const input = (Array.isArray(rows) ? rows : []).slice(0, MAX_USERS);
    const before = this.users(repoPath);
    const users = cleanUsers(input);
    // cleanUsers で外れた行があるので、残った行と入力を名前・ログイン ID で対応づける
    const pending = [];
    let i = 0;
    for (const r of input) {
      if (!r || typeof r !== 'object' || (!str(r.name, MAX_FIELD) && !str(r.login, MAX_FIELD))) continue;
      const u = users[i++];
      if (!u) break;
      const pw = String(r.password == null ? '' : r.password).slice(0, MAX_PASSWORD);
      if (pw) pending.push(['set', u.id, pw]);
      else if (r.clearPassword) pending.push(['delete', u.id]);
    }
    if (pending.some(([k]) => k === 'set') && !this.secrets) throw new Error(tr('パスワードを保存できません'));
    for (const [k, id, pw] of pending) {
      if (k === 'set') this.secrets.set(passwordSecret(repoPath, id), pw);
      else if (this.secrets) this.secrets.delete(passwordSecret(repoPath, id));
    }
    const keep = new Set(users.map((u) => u.id));
    for (const old of before) if (!keep.has(old.id) && this.secrets) this.secrets.delete(passwordSecret(repoPath, old.id));
    if (typeof this.store.setRepoSettingsByUser === 'function') this.store.setRepoSettingsByUser(repoPath, { e2eUsers: users });
    else this.store.setRepoSettings(repoPath, { e2eUsers: users });
    if (typeof this.store.save === 'function') this.store.save();
    return this.state(repoPath);
  }

  // ID・名前・ログイン ID・役割のどれかで探す（大文字小文字は見ない）
  find(repoPath, key) {
    const k = String(key || '').trim().toLowerCase();
    if (!k) return null;
    const list = this.users(repoPath);
    for (const field of ['id', 'name', 'login', 'role']) {
      const hit = list.find((u) => String(u[field] || '').toLowerCase() === k);
      if (hit) return hit;
    }
    return null;
  }

  // ログインに使う ID とパスワード（メインプロセスの中だけで使う）
  credentials(repoPath, key) {
    const user = this.find(repoPath, key);
    if (!user) return null;
    return { user, login: user.login, password: this.password(repoPath, user.id) };
  }

  // e2e テストのコマンドに渡す E2E_USERS の中身（パスワード入り）
  envUsers(repoPath) {
    return this.users(repoPath).map((u) => {
      let password = '';
      try {
        password = this.password(repoPath, u.id);
      } catch {
        password = '';
      }
      return { id: u.id, name: u.name, role: u.role, login: u.login, password, note: u.note };
    });
  }
}

// 出力に出たパスワードを伏せる（短すぎるものは、ふつうの文字と区別できないので伏せない）
function maskSecrets(text, secrets) {
  let out = String(text || '');
  for (const s of [...new Set((secrets || []).filter((x) => typeof x === 'string' && x.length >= 3))].sort((a, b) => b.length - a.length)) out = out.split(s).join('••••');
  return out;
}

// ---------- エージェントへの指示 ----------

/**
 * @param {{ users: object[], command: string, browser: boolean, runTool: boolean }} o
 *   browser: 内蔵ブラウザのツール（browser_*）を使える / runTool: e2e_run でコマンドを動かせる
 */
function e2eNote({ users = [], command = '', browser = false, runTool = false } = {}) {
  const lines = [
    '## e2e テスト（このタスクでは自動で実行します）',
    '',
    'このタスクでは、実装が終わったら、レビューに出す前に e2e テストを実行してください。何をどう確かめるかは、このタスクの内容と変更から決めてください。画面にも動きにも関係しない変更（ドキュメント・コメントだけなど）のときは、実行せずに、その理由を返事に書いてください。失敗したら直して、もう一度実行してください。',
    '',
    '### 1. 内蔵ブラウザでの確認',
  ];
  if (browser) {
    lines.push(
      '`mcp__agent_kanban__browser_*` のツールで開発サーバーのページを開き、変えた機能を、ユーザーが使う流れのとおりに実際に操作して確かめてください（使い方は下の「画面での動作確認」と同じです）。最後に必ず `browser_finish` を呼んでください。',
      'ログインが要るときは `browser_login`（user にテスト用ユーザーの名前か ID、path にログインのページ）を使ってください。パスワードはアプリが入力します。パスワードを聞いたり、ファイルから探したりしないでください。',
    );
  } else {
    lines.push('この環境では内蔵ブラウザのツールを使えません（Claude Code で動かしたときだけ使えます）。この確認は飛ばし、そのことを返事に書いてください。');
  }
  lines.push('', '### 2. リポジトリの e2e テストのコマンド');
  if (command && runTool) {
    lines.push(`\`mcp__agent_kanban__e2e_run\` で、プロジェクトに設定された e2e テストのコマンド（\`${command.split('\n').join(' && ')}\`）を動かしてください。テスト用ユーザー（パスワード入り）は、アプリが環境変数 \`E2E_USERS\`（JSON の配列。id・name・role・login・password・note）で渡します。タスクに合うテストを足したり直したりしたときも、このツールで動かしてください。`);
  } else if (command) {
    lines.push(`プロジェクトに設定された e2e テストのコマンド（\`${command.split('\n').join(' && ')}\`）を動かしてください。この環境ではテスト用ユーザーのパスワードを渡せないので、ログインが要るテストが落ちたときは、そのことを返事に書いてください。`);
  } else {
    lines.push('プロジェクトに e2e テストのコマンドが設定されていません。package.json などから e2e テストのコマンド（Playwright・Cypress など）を探して動かしてください。見つからなければ飛ばし、そのことを返事に書いてください（テスト用ユーザーのパスワードは渡されません）。');
  }
  lines.push('', '### テスト用ユーザー');
  if (users.length) {
    lines.push('プロジェクトに登録されているユーザーです（パスワードは書いていません）。役割と説明から、このタスクを確かめるのに合うユーザーを選んでください。権限によって動きが変わる変更なら、複数のユーザーで確かめてください。', '');
    for (const u of users) lines.push(`- ${u.name}（ID: ${u.id}${u.role ? `・役割: ${u.role}` : ''}${u.login ? `・ログイン: ${u.login}` : ''}）${u.note ? `: ${u.note}` : ''}`);
  } else {
    lines.push('登録されていません。ログインが要る画面を確かめる必要があれば、設定の「スクリプト」の「テスト用ユーザー」に登録してほしいと、返事に書いてください。');
  }
  lines.push('', '最後に、返事に e2e テストの結果（何を確かめたか・どのユーザーで・通ったか・飛ばしたものとその理由）を短くまとめてください。');
  return lines.join('\n');
}

function withE2eNote(prompt, opts) {
  return `${prompt}\n\n---\n\n${e2eNote(opts)}`;
}

// ---------- e2e テストのコマンドを動かす（MCP の e2e_run） ----------

class E2eRunner {
  /**
   * @param {{ agents: object, store: object, users: E2eUsers, start?: Function, timeoutMs?: number }} p
   */
  constructor({ agents, store, users, start = startScript, timeoutMs = RUN_TIMEOUT_MS }) {
    this.agents = agents;
    this.store = store;
    this.users = users;
    this.start = start;
    this.timeoutMs = timeoutMs;
    this.running = new Map(); // cardId → 動いているもの
  }

  /** @returns {Promise<{ text: string }>} */
  async run(cardId) {
    const c = this.store.card(cardId);
    if (!c) throw new Error(tr('タスクが見つかりません'));
    if (c.e2e !== true) throw new Error(tr('このタスクでは、e2e テストを自動で実行する設定になっていません'));
    if (!c.worktreePath) throw new Error(tr('worktree がありません'));
    const command = cleanCommand(this.store.repoSettings(c.repoPath).e2eCommand);
    if (!command) throw new Error(tr('このプロジェクトには e2e テストのコマンドが設定されていません（設定の「スクリプト」で設定できます）'));
    if (this.running.has(cardId)) throw new Error(tr('e2e テストはもう動いています。終わるまで待ってください'));
    await this.agents.ensureDevPort(c);
    const users = this.users ? this.users.envUsers(c.repoPath) : [];
    const secrets = users.map((u) => u.password);
    const env = { ...this.agents.scriptEnv(c), E2E_USERS: JSON.stringify(users) };
    let output = '';
    const job = this.start({ cwd: c.worktreePath, script: command, env, timeoutMs: this.timeoutMs, onOutput: (t) => (output = appendOutput(output, t)) });
    this.running.set(cardId, job);
    this.agents.log(c, 'system', tr('e2e テストのコマンドを動かします: {command}', { command: command.split('\n').join(' && ') }));
    let r;
    try {
      r = await job.done;
    } finally {
      this.running.delete(cardId);
    }
    const passed = r.code === 0 && !r.timedOut && !r.stopped;
    const shown = maskSecrets(output, secrets);
    const card = this.store.card(cardId);
    if (card) {
      card.e2eResult = { at: Date.now(), passed, code: r.code == null ? null : r.code, timedOut: !!r.timedOut };
      this.agents.log(card, passed ? 'system' : 'error', passed ? tr('e2e テスト: 通りました') : r.timedOut ? tr('e2e テスト: 時間切れで止めました') : tr('e2e テスト: 失敗しました（終了コード {code}）', { code: r.code == null ? '-' : r.code }));
      this.agents.changed(card);
    }
    const head = passed ? 'E2E tests passed (exit code 0).' : r.timedOut ? `E2E tests timed out after ${Math.round(this.timeoutMs / 60000)} minutes and were stopped.` : `E2E tests failed (exit code ${r.code == null ? '-' : r.code}${r.error ? `, ${r.error}` : ''}).`;
    const tail = shown.length > MAX_OUTPUT ? `…\n${shown.slice(-MAX_OUTPUT)}` : shown;
    return { text: `${head}\n\nOutput:\n${tail.trim() || '(no output)'}` };
  }

  stopAll() {
    for (const job of this.running.values()) job.stop();
  }
}

module.exports = {
  MAX_USERS,
  passwordSecret,
  cleanUsers,
  cleanCommand,
  maskCredentials,
  restore,
  buildUsersPrompt,
  parseUsersReply,
  convertUsers,
  maskSecrets,
  e2eNote,
  withE2eNote,
  E2eUsers,
  E2eRunner,
};
