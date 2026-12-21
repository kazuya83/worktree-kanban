// e2e テスト（新しいタスクのチェック「e2e テストを自動で実行する」）とテスト用ユーザー:
// src/e2e.js・src/agent-verify.js（browser_login）・src/permission-mcp.js（e2e_run）・src/agent.js（指示・MCP）
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const E2e = require('../src/e2e');
const { AgentVerify, TOOL_NAMES } = require('../src/agent-verify');
const { VERIFY_TOOLS, E2E_TOOLS, loadSettings } = require('../src/permission-mcp');
const { pickRepoSettings, REPO_SETTING_KEYS, DEFAULT_SETTINGS } = require('../src/store');
const { NOT_SHARED } = require('../src/shared-settings');
const VerifyView = require('../renderer/verify-view');
const I18n = require('../renderer/i18n');

const SCRIPT = path.join(__dirname, '..', 'src', 'permission-mcp.js');

// OS の安全な保存先の代わり（暗号化はしないが、値を分けて持つ）
function fakeSecrets() {
  const items = new Map();
  return {
    items,
    available: () => true,
    has: (k) => items.has(k),
    get: (k) => items.get(k) || '',
    set: (k, v) => items.set(k, v),
    delete: (k) => items.delete(k),
  };
}

function fakeStore(rs = {}, cards = []) {
  const settings = { ...rs };
  return {
    cards,
    saved: 0,
    repoSettings: () => pickRepoSettings(settings),
    setRepoSettingsByUser: (dir, patch) => Object.assign(settings, patch),
    save() {
      this.saved++;
    },
    card: (id) => cards.find((x) => x.id === id),
  };
}

// ---------- 設定 ----------

test('設定: プロジェクトごとの項目。初期値はチェックなし・コマンドなし・ユーザーなし。コマンドだけはチームで共有しない', () => {
  for (const k of ['e2eDefault', 'e2eCommand', 'e2eUsers']) assert.ok(REPO_SETTING_KEYS.includes(k), k);
  assert.strictEqual(DEFAULT_SETTINGS.e2eDefault, false);
  assert.strictEqual(pickRepoSettings({}).e2eCommand, '');
  assert.deepStrictEqual(pickRepoSettings({}).e2eUsers, []);
  assert.strictEqual(pickRepoSettings({ e2eDefault: 'yes' }).e2eDefault, false);
  assert.strictEqual(pickRepoSettings({ e2eDefault: true }).e2eDefault, true);
  assert.ok(NOT_SHARED.includes('e2eCommand'), 'エージェントが承認なしで動かすコマンドは、リポジトリのファイルから受け取らない');
  assert.ok(!NOT_SHARED.includes('e2eUsers'));
});

test('ユーザーの一覧: 名前もログイン ID もない行は外し、ID がなければ名前とログイン ID から毎回同じ ID を付ける。パスワードは持たない', () => {
  const a = E2e.cleanUsers([{ name: '管理者', login: 'admin@example.com', role: 'admin', password: 'secret1' }, { name: '', login: '' }, null, { login: 'u@example.com' }]);
  assert.strictEqual(a.length, 2);
  assert.strictEqual(a[0].password, undefined);
  assert.strictEqual(a[1].name, 'u@example.com', '名前がなければログイン ID');
  assert.deepStrictEqual(E2e.cleanUsers([{ name: '管理者', login: 'admin@example.com' }])[0].id, a[0].id, '同じユーザーは同じ ID');
  const dup = E2e.cleanUsers([{ id: 'x', name: 'A' }, { id: 'x', name: 'B' }]);
  assert.notStrictEqual(dup[0].id, dup[1].id, 'ID は重ならない');
  assert.strictEqual(E2e.cleanUsers(Array.from({ length: 30 }, (_, i) => ({ name: `u${i}` }))).length, E2e.MAX_USERS);
});

// ---------- 文章から一覧を作る（AI） ----------

test('文章から一覧: ログイン ID・パスワードは印に置き換えて AI に送り、返ってきた一覧で元に戻す。複数のユーザーを読む', async () => {
  const text = '管理者 admin@example.com / Pa$$w0rd!（ユーザーを消せる）、一般ユーザー user@example.com / hunter2、閲覧だけ PW:viewpass ID:viewer01';
  let sent = '';
  const ask = async (prompt) => {
    sent = prompt;
    const marks = [...new Set([...prompt.matchAll(/⟦\d+⟧/g)].map((m) => m[0]))].sort((x, y) => parseInt(x.slice(1), 10) - parseInt(y.slice(1), 10)); // 説明の例の ⟦1⟧ と重ならないように、番号の順に1つずつ
    // AI は印をそのまま値に入れる
    return JSON.stringify({
      users: [
        { name: '管理者', role: '管理者', login: marks[0], password: marks[1], note: 'ユーザーを消せる' },
        { name: '一般ユーザー', role: '一般', login: marks[2], password: marks[3], note: '' },
        { name: '閲覧だけ', role: '閲覧', login: marks[5], password: marks[4], note: '' },
      ],
    });
  };
  const list = await E2e.convertUsers(ask, text);
  for (const secret of ['admin@example.com', 'Pa$$w0rd!', 'user@example.com', 'hunter2', 'viewpass', 'viewer01']) assert.ok(!sent.includes(secret), `AI に送らない: ${secret}`);
  assert.match(sent, /管理者/, '日本語の説明は送る');
  assert.match(sent, /PW:⟦\d+⟧/, '見出しの語は残す');
  assert.deepStrictEqual(
    list.map((u) => [u.name, u.login, u.password]),
    [
      ['管理者', 'admin@example.com', 'Pa$$w0rd!'],
      ['一般ユーザー', 'user@example.com', 'hunter2'],
      ['閲覧だけ', 'viewer01', 'viewpass'],
    ],
  );
});

test('文章から一覧: 空の文章・読めない返事・ユーザーのない返事はエラーにする。コードブロックで返ってきても読む', async () => {
  await assert.rejects(E2e.convertUsers(async () => '{}', '  '), /説明を書いてください/);
  await assert.rejects(E2e.convertUsers(async () => 'わかりません', 'a'), /読み取れませんでした/);
  await assert.rejects(E2e.convertUsers(async () => '{"users":[]}', 'a'), /見つけられませんでした/);
  const list = await E2e.convertUsers(async () => '```json\n{"users":[{"name":"A","login":"a"}]}\n```', 'A a');
  assert.deepStrictEqual(list, [{ name: 'A', role: '', login: 'a', password: '', note: '' }]);
});

// ---------- ユーザーとパスワードの保存 ----------

test('保存: パスワードは secrets にだけ入れ、一覧（画面に返すもの）には有無だけ。空なら前のまま、外したユーザーのパスワードは消す', () => {
  const secrets = fakeSecrets();
  const store = fakeStore();
  const users = new E2e.E2eUsers({ store, secrets });
  let st = users.save('/repo', [
    { name: '管理者', role: '管理者', login: 'admin@example.com', password: 'adminpass', note: '全部できる' },
    { name: '一般', login: 'user@example.com', password: 'userpass' },
  ]);
  assert.strictEqual(st.users.length, 2);
  assert.ok(st.users.every((u) => u.hasPassword && u.password === undefined));
  assert.ok(!JSON.stringify(store.repoSettings('/repo')).includes('adminpass'), '設定にはパスワードを入れない');
  const [admin, normal] = st.users;
  assert.strictEqual(secrets.get(E2e.passwordSecret('/repo', admin.id)), 'adminpass');

  // 名前を直す（パスワードは空 = 前のまま）。一般ユーザーは外す
  st = users.save('/repo', [{ ...admin, name: '管理者2', password: '' }]);
  assert.strictEqual(st.users[0].name, '管理者2');
  assert.strictEqual(users.password('/repo', admin.id), 'adminpass');
  assert.ok(!secrets.has(E2e.passwordSecret('/repo', normal.id)), '外したユーザーのパスワードは消す');
  assert.ok(store.saved >= 2);

  // 名前・ID・ログイン ID・役割で探せる。大文字小文字は見ない
  assert.strictEqual(users.credentials('/repo', admin.id).password, 'adminpass');
  assert.strictEqual(users.credentials('/repo', 'ADMIN@example.com').user.id, admin.id);
  assert.strictEqual(users.credentials('/repo', 'だれ'), null);
  assert.deepStrictEqual(users.envUsers('/repo'), [{ id: admin.id, name: '管理者2', role: '管理者', login: 'admin@example.com', password: 'adminpass', note: '全部できる' }]);

  st = users.save('/repo', [{ ...st.users[0], clearPassword: true }]);
  assert.strictEqual(st.users[0].hasPassword, false);
});

test('保存: OS の安全な保存先がなければ、パスワードは保存できない', () => {
  const users = new E2e.E2eUsers({ store: fakeStore(), secrets: null });
  assert.throws(() => users.save('/repo', [{ name: 'A', password: 'p' }]), /パスワードを保存できません/);
  assert.strictEqual(users.save('/repo', [{ name: 'A' }]).users.length, 1, 'パスワードなしなら保存できる');
});

// ---------- エージェントへの指示 ----------

test('指示: ユーザーの名前・役割・ログイン ID・説明を並べ、パスワードは書かない。タスクに合うユーザーを選ばせ、飛ばすときは理由を書かせる', () => {
  const users = [
    { id: 'a1', name: '管理者', role: 'admin', login: 'admin@example.com', note: '全部できる' },
    { id: 'b2', name: '一般', role: '', login: 'u@example.com', note: '' },
  ];
  const p = E2e.withE2eNote('やること', { users, command: 'npx playwright test', browser: true, runTool: true });
  assert.ok(p.startsWith('やること\n\n---\n\n## e2e テスト'));
  assert.match(p, /管理者（ID: a1・役割: admin・ログイン: admin@example\.com）: 全部できる/);
  assert.match(p, /複数のユーザーで確かめて/);
  assert.match(p, /理由を返事に書いて/);
  assert.match(p, /browser_login/);
  assert.match(p, /mcp__agent_kanban__e2e_run/);
  assert.match(p, /npx playwright test/);
  assert.match(p, /E2E_USERS/);
  assert.ok(!/password":|adminpass/.test(p));

  const noCmd = E2e.e2eNote({ users: [], command: '', browser: false, runTool: false });
  assert.match(noCmd, /package\.json などから e2e テストのコマンド/);
  assert.match(noCmd, /内蔵ブラウザのツールを使えません/);
  assert.match(noCmd, /登録されていません/);
  assert.match(E2e.e2eNote({ command: 'npm run e2e', runTool: false }), /パスワードを渡せない/);
});

// ---------- e2e テストのコマンド（e2e_run） ----------

function runnerHarness({ code = 0, output = '', card = {}, rs = {} } = {}) {
  const secrets = fakeSecrets();
  const c = { id: 'c1', e2e: true, repoPath: '/repo', worktreePath: '/wt', devPort: 20000, logs: [], ...card };
  const store = fakeStore({ e2eCommand: 'npx playwright test', ...rs }, [c]);
  const users = new E2e.E2eUsers({ store, secrets });
  users.save('/repo', [{ name: '管理者', login: 'admin@example.com', password: 'topsecret' }]);
  const calls = [];
  const logs = [];
  const agents = {
    ensureDevPort: async () => {},
    scriptEnv: (cc) => ({ WORKTREE_KANBAN_TASK_ID: cc.id, PORT: String(cc.devPort) }),
    log: (cc, kind, text) => logs.push({ kind, text }),
    changed: () => {},
  };
  const start = (o) => {
    calls.push(o);
    o.onOutput(output);
    return { done: Promise.resolve({ code }), stop: () => {} };
  };
  return { runner: new E2e.E2eRunner({ agents, store, users, start }), c, calls, logs };
}

test('e2e_run: 設定したコマンドを worktree で動かし、E2E_USERS（パスワード入り）とポートを渡す。出力のパスワードは伏せて返す', async () => {
  const h = runnerHarness({ code: 1, output: 'login admin@example.com with topsecret\n1 failed' });
  const r = await h.runner.run('c1');
  assert.strictEqual(h.calls[0].cwd, '/wt');
  assert.strictEqual(h.calls[0].script, 'npx playwright test');
  assert.strictEqual(h.calls[0].env.PORT, '20000');
  const envUsers = JSON.parse(h.calls[0].env.E2E_USERS);
  assert.strictEqual(envUsers[0].password, 'topsecret');
  assert.strictEqual(envUsers[0].login, 'admin@example.com');
  assert.ok(!r.text.includes('topsecret'), 'エージェントに返す出力にパスワードを出さない');
  assert.match(r.text, /with ••••/);
  assert.match(r.text, /failed \(exit code 1\)/);
  assert.deepStrictEqual({ passed: h.c.e2eResult.passed, code: h.c.e2eResult.code }, { passed: false, code: 1 });
  assert.ok(h.logs.some((l) => l.kind === 'error' && /失敗しました（終了コード 1）/.test(l.text)));
  assert.ok(!h.logs.some((l) => l.text.includes('topsecret')));

  const ok = runnerHarness({ code: 0, output: 'all passed' });
  assert.match((await ok.runner.run('c1')).text, /passed \(exit code 0\)/);
  assert.strictEqual(ok.c.e2eResult.passed, true);
});

test('e2e_run: チェックしていないタスク・コマンドのないプロジェクトでは動かさない', async () => {
  await assert.rejects(runnerHarness({ card: { e2e: false } }).runner.run('c1'), /自動で実行する設定になっていません/);
  await assert.rejects(runnerHarness({ rs: { e2eCommand: '' } }).runner.run('c1'), /コマンドが設定されていません/);
  await assert.rejects(runnerHarness().runner.run('nope'), /タスクが見つかりません/);
});

test('出力のパスワードを伏せる: 長いものから伏せ、短すぎるものは伏せない', () => {
  assert.strictEqual(E2e.maskSecrets('abc abcdef ab', ['abc', 'abcdef', 'ab']), '•••• •••• ab');
});

// ---------- browser_login（src/agent-verify.js） ----------

function loginHarness({ card = {}, rs = {}, elements } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'e2e-login-'));
  const calls = [];
  const els = elements || {
    'input[type="password"]': { x: 10, y: 50, tag: 'input', label: '', secret: true, editable: true },
    'input[type="email"]': { x: 10, y: 20, tag: 'input', label: 'メール', editable: true },
  };
  let url = '';
  const browser = {
    async goto(u) {
      calls.push(['goto', u]);
      url = u;
      return '';
    },
    async locate(q) {
      calls.push(['locate', q.selector || q.text || q.ref]);
      return els[q.selector] || null;
    },
    async type(q, at, text, o) {
      calls.push(['type', q.selector, text, !!o.submit]);
    },
    async snapshot() {
      return { url, title: 'T', text: 'ようこそ', items: [] };
    },
    url: () => url,
    takeErrors: () => [],
    async frame() {
      return { width: 4, height: 4, data: Buffer.alloc(64), scale: 1 };
    },
    async png() {
      return Buffer.from('PNG');
    },
    destroy() {},
  };
  const c = { id: 'c1', status: 'running', repoPath: dir, worktreePath: dir, devPort: 20000, devPortCount: 10, e2e: true, ...card };
  const cards = [c];
  const settings = { agentVerify: false, ...rs };
  const store = { cards, repoSettings: () => pickRepoSettings(settings), setRepoSettingsByUser: (d, p) => Object.assign(settings, p), card: (id) => cards.find((x) => x.id === id) };
  const secrets = fakeSecrets();
  const users = new E2e.E2eUsers({ store, secrets });
  const logs = [];
  const agents = { changed() {}, log: (cc, kind, text) => logs.push(text), ensureDevPort: async () => {}, scriptRuns: new Map(), startScriptNow: async () => {} };
  const av = new AgentVerify({ agents, store, dir, users, openBrowser: () => browser, encode: (f) => Buffer.from(`GIF${f.length}`), waitServer: async () => true, waitMs: 10 });
  return { av, c, calls, users, logs, cleanup: () => fs.rmSync(dir, { recursive: true, force: true }) };
}

test('browser_login: アプリがログイン ID とパスワードを入れて送る。パスワードは返事・手順・ログに出さない。動作確認が OFF でも e2e のタスクなら使える', async () => {
  const h = loginHarness();
  try {
    h.users.save(h.c.repoPath, [{ name: '管理者', role: 'admin', login: 'admin@example.com', password: 'S3cret!pw' }]);
    const r = await h.av.handle('c1', 'login', { user: '管理者', path: '/login' });
    assert.deepStrictEqual(h.calls[0], ['goto', 'http://localhost:20000/login']);
    const typed = h.calls.filter((x) => x[0] === 'type');
    assert.deepStrictEqual(typed, [
      ['type', 'input[type="email"]', 'admin@example.com', false],
      ['type', 'input[type="password"]', 'S3cret!pw', true],
    ]);
    assert.ok(!r.text.includes('S3cret!pw'));
    assert.match(r.text, /Submitted the login form as "管理者"/);
    await h.av.handle('c1', 'finish', { passed: true, summary: 'ok' });
    const all = JSON.stringify(h.c.agentVerify) + h.logs.join('\n');
    assert.ok(!all.includes('S3cret!pw'), '録画の手順・ログにパスワードを残さない');
    assert.match(JSON.stringify(h.c.agentVerify.runs[0].steps), /管理者 \(admin@example\.com\)/);
  } finally {
    h.cleanup();
  }
});

test('browser_login: ユーザーが見つからない・パスワードがない・欄がないときは分かるように断る。e2e でも動作確認 ON でもないタスクでは使えない', async () => {
  const h = loginHarness();
  try {
    await h.av.handle('c1', 'open', { path: '/' });
    await assert.rejects(h.av.handle('c1', 'login', { user: '管理者' }), /登録されていません/);
    h.users.save(h.c.repoPath, [{ name: '管理者', login: 'a@example.com' }]);
    await assert.rejects(h.av.handle('c1', 'login', { user: 'だれ' }), /見つかりません。登録してあるユーザー: 管理者/);
    await assert.rejects(h.av.handle('c1', 'login', { user: '管理者' }), /パスワードが保存されていません/);
    await assert.rejects(h.av.handle('c1', 'login', {}), /user/);
    h.users.save(h.c.repoPath, [{ name: '管理者', login: 'a@example.com', password: 'pppp' }]);
    await assert.rejects(h.av.handle('c1', 'login', { user: '管理者', path: 'http://example.com/' }), /開発サーバー/);
  } finally {
    h.cleanup();
  }
  const none = loginHarness({ elements: {} });
  try {
    none.users.save(none.c.repoPath, [{ name: 'A', login: 'a', password: 'pppp' }]);
    await assert.rejects(none.av.handle('c1', 'login', { user: 'A', path: '/login' }), /パスワードの欄が見つかりませんでした/);
  } finally {
    none.cleanup();
  }
  const off = loginHarness({ card: { e2e: false } });
  try {
    await assert.rejects(off.av.handle('c1', 'open', { path: '/' }), /OFF になっています/);
  } finally {
    off.cleanup();
  }
});

// ---------- MCP ----------

test('MCP: browser_login は browser_* のひとつ。e2e_run は KANBAN_E2E=1 のときだけ。設定ファイルからも読む', () => {
  assert.ok(TOOL_NAMES.includes('browser_login'));
  assert.ok(VERIFY_TOOLS.some((t) => t.name === 'browser_login'));
  assert.deepStrictEqual(E2E_TOOLS.map((t) => t.name), ['e2e_run']);
  assert.strictEqual(loadSettings({ KANBAN_PORT: '1', KANBAN_TOKEN: 't', KANBAN_LANGUAGE: 'en', KANBAN_VERIFY: '1', KANBAN_E2E: '1' }, []).e2e, true);
  assert.strictEqual(loadSettings({ KANBAN_PORT: '1', KANBAN_TOKEN: 't', KANBAN_LANGUAGE: 'en', KANBAN_VERIFY: '1', KANBAN_E2E: '0' }, []).e2e, undefined);
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'e2e-mcp-'));
  try {
    const file = path.join(tmp, 'c.json');
    fs.writeFileSync(file, JSON.stringify({ mcpServers: { agent_kanban: { env: { KANBAN_PORT: '1', KANBAN_TOKEN: 't', KANBAN_CARD: 'c', KANBAN_LANGUAGE: 'en', KANBAN_VERIFY: '1', KANBAN_E2E: '1' } } } }));
    assert.strictEqual(loadSettings({}, ['exe', SCRIPT, file]).e2e, true);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

// ---------- 画面 ----------

test('画面: e2e のタスクは、動作確認が OFF でも「動作確認」タブを出す', () => {
  assert.strictEqual(VerifyView.visible({ worktreePath: '/w', e2e: true }, { agentVerify: false }), true);
  assert.strictEqual(VerifyView.visible({ worktreePath: '/w' }, { agentVerify: false }), false);
});

test('画面: 新しいタスクにチェックがあり、最初の状態はプロジェクトの設定。作るときに送る。設定にコマンドとテスト用ユーザーの欄がある', () => {
  const src = fs.readFileSync(path.join(__dirname, '..', 'renderer', 'renderer.js'), 'utf8');
  assert.match(src, /id="nE2e" \$\{\(state\.board\.settings \|\| \{\}\)\.e2eDefault === true \? 'checked' : ''\}/);
  assert.match(src, /e2e: \$\('nE2e'\) \? \$\('nE2e'\)\.checked : undefined/);
  for (const id of ['sE2eDefault', 'sE2eCommand', 'sE2eText', 'sE2eParse', 'sE2eUsers', 'sE2eAdd']) assert.match(src, new RegExp(`id="${id}"`), id);
  assert.match(src, /api\.e2eSaveUsers\(/);
  assert.match(src, /api\.e2eParseUsers\(text\)/);
  const preload = fs.readFileSync(path.join(__dirname, '..', 'preload.js'), 'utf8');
  for (const ch of ['e2e:users', 'e2e:saveUsers', 'e2e:parseUsers']) assert.ok(preload.includes(`'${ch}'`), ch);
});

test('新しい文言は4言語の訳がある', () => {
  const files = ['src/e2e.js', 'src/agent-verify.js', 'renderer/verify-view.js'];
  const src = files.map((f) => fs.readFileSync(path.join(__dirname, '..', f), 'utf8')).join('\n');
  const keys = [];
  const re = /\btr\(\s*'((?:\\'|[^'])*)'/g;
  let m;
  while ((m = re.exec(src))) keys.push(Function(`return '${m[1]}'`)());
  const renderer = fs.readFileSync(path.join(__dirname, '..', 'renderer', 'renderer.js'), 'utf8');
  while ((m = re.exec(renderer))) {
    const k = Function(`return '${m[1]}'`)();
    if (/e2e|テスト用ユーザー|ユーザーを|ログイン ID|役割|保存済み（変えるときだけ）|一覧を作っています|一覧に入れました|文章から一覧|文章は保存しません|まだ登録していません|この版のホストでは使えません|説明（確かめられること/.test(k)) keys.push(k);
  }
  assert.ok(keys.length > 30);
  for (const k of keys) for (const l of ['en', 'es', 'fr', 'zh']) assert.ok(I18n.has(k, l), `${l}: ${k}`);
});

// ---------- エージェントの起動（agent.js） ----------

test('起動: チェックしたタスクだけ、指示に e2e の手順とユーザーを添え、ブラウザのツールと e2e_run を承認なしで使えるようにする', async () => {
  const { Store } = require('../src/store');
  const { AgentManager } = require('../src/agent');
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'e2e-agent-'));
  const repo = path.join(tmp, 'repo');
  fs.mkdirSync(repo);
  const g = (...a) => execFileSync('git', a, { cwd: repo });
  g('init', '-q', '-b', 'main');
  fs.writeFileSync(path.join(repo, 'README.md'), 'hi\n');
  g('add', '.');
  g('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'init');
  const argsLog = path.join(tmp, 'args.log');
  const fakeBin = path.join(tmp, 'claude');
  fs.writeFileSync(fakeBin, `#!/bin/sh\nFAKE_ARGS_LOG="${argsLog}" exec "${process.execPath}" "${path.join(__dirname, 'fake-claude.js')}" "$@"\n`, { mode: 0o755 });
  const store = new Store(path.join(tmp, 'data', 'board.json'));
  Object.assign(store.settings, { repoPath: repo, claudePath: fakeBin, maxParallel: 2, permissionMode: 'bypassPermissions', specCheck: false, agentVerify: false });
  store.setRepoSettings(repo, { e2eCommand: 'npx playwright test', e2eUsers: [{ id: 'adm', name: '管理者', role: 'admin', login: 'admin@example.com', note: '全部できる' }] });
  const agents = new AgentManager(store, { mcpScript: SCRIPT, mcpDir: path.join(tmp, 'data', 'mcp'), nodeBin: process.execPath });
  agents.setPermissionEndpoint(1, 'tok');
  try {
    // 指定がなければプロジェクトの設定 e2eDefault（初期値はチェックなし）
    const plain = agents.createTask({ title: 'plain', prompt: 'x' })[0];
    assert.strictEqual(plain.e2e, undefined);
    assert.strictEqual(agents.verifyEnabled(plain), false);
    store.setRepoSettings(repo, { e2eDefault: true });
    assert.strictEqual(agents.createTask({ title: 'def', prompt: 'x' })[0].e2e, true);
    assert.strictEqual(agents.createTask({ title: 'no', prompt: 'x', e2e: false })[0].e2e, undefined, '画面でチェックを外したら使わない');
    assert.strictEqual(agents.createTask({ title: 'ro', prompt: 'x', e2e: true, readOnly: true })[0].e2e, undefined, 'ソースを変えないタスクには付けない');

    const a = agents.createTask({ title: 'e2e', prompt: 'ログイン画面を直す', e2e: true })[0];
    assert.strictEqual(a.e2e, true);
    assert.strictEqual(agents.verifyEnabled(a), true, '動作確認が OFF でも、e2e のタスクではブラウザを使える');
    assert.strictEqual(agents.e2eRunEnabled(a), true);
    const env = JSON.parse(fs.readFileSync(agents.writeMcpConfig(a), 'utf8')).mcpServers.agent_kanban.env;
    assert.strictEqual(env.KANBAN_VERIFY, '1');
    assert.strictEqual(env.KANBAN_E2E, '1');
    assert.ok(!JSON.stringify(env).includes('E2E_USERS'), 'パスワードはエージェントの環境変数に渡さない');

    agents.start(a.id);
    const deadline = Date.now() + 10000;
    const said = () => (store.card(a.id).logs || []).map((l) => l.text).join('\n');
    while (Date.now() < deadline && !said().includes('## e2e テスト')) await new Promise((r) => setTimeout(r, 50));
    assert.match(said(), /## e2e テスト（このタスクでは自動で実行します）/);
    assert.match(said(), /管理者（ID: adm・役割: admin・ログイン: admin@example\.com）: 全部できる/);
    const line = fs
      .readFileSync(argsLog, 'utf8')
      .trim()
      .split('\n')
      .map((l) => JSON.parse(l))
      .find((l) => l.kind === 'claude' && l.args.includes('--allowedTools'));
    assert.ok(line);
    assert.ok(line.args.includes('mcp__agent_kanban__browser_login'));
    assert.ok(line.args.includes('mcp__agent_kanban__e2e_run'));
  } finally {
    for (const c of store.cards) {
      try {
        agents.stop(c.id);
      } catch {
        /* 止まっている */
      }
    }
    await new Promise((r) => setTimeout(r, 300));
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
