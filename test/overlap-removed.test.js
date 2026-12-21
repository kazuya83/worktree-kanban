// 「ファイルの重なり（衝突の予告）」は廃止した。前の版で保存したカードの項目・通知を読み込んでも、捨てて動く
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { Store, dropOverlapFields } = require('../src/store');
const { AgentManager } = require('../src/agent');

test('前の版で保存した重なりの項目と通知は、読み込むときに捨てる', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'worktree-kanban-overlap-removed-'));
  try {
    const file = path.join(tmp, 'board.json');
    const cards = [
      { id: 'a', title: 'A', status: 'review', overlaps: [{ with: 'b', files: [{ file: 'x.js', funcs: [] }], at: 1 }], overlapAck: { b: 'x.js' } },
      { id: 'b', title: 'B', status: 'review', overlapHold: { with: 'a', at: 1, files: ['x.js'], stopped: true } },
      { id: 'c', title: 'C', status: 'running' },
    ];
    const notifications = [
      { id: 'n1', kind: 'overlap', title: 'ファイルの重なり: A' },
      { id: 'n2', kind: 'review', title: 'レビュー待ち' },
    ];
    fs.writeFileSync(file, JSON.stringify({ cards, notifications }));
    const store = new Store(file);
    assert.deepStrictEqual(store.data.cards.map((c) => c.id), ['a', 'b', 'c'], 'カードはそのまま残す');
    for (const c of store.data.cards) {
      assert.ok(!('overlaps' in c) && !('overlapAck' in c), `${c.id} から重なりの項目を外す`);
    }
    assert.ok(store.data.cards[1].overlapHold, '待っていた指示があるかもしれないので、待たせた印は AgentManager が中断に移すまで残す');
    assert.deepStrictEqual(store.data.notifications.map((n) => n.id), ['n2'], '重なりの通知だけ捨てる');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('dropOverlapFields は壊れた値があっても止まらない', () => {
  assert.deepStrictEqual(dropOverlapFields([null, 1, { id: 'x', overlaps: [], overlapAck: {} }]), [null, 1, { id: 'x' }]);
  assert.strictEqual(dropOverlapFields(undefined), undefined);
});

test('重なりで待たせていたタスクは、起動したときに「中断」に移し、自動では動かさない', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'worktree-kanban-overlap-hold-'));
  const file = path.join(tmp, 'data', 'board.json');
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const att = [{ name: 'shot.png', path: path.join(tmp, 'shot.png') }];
  const cards = [
    // 動かす前に待たせた: 待っていた指示と添付を持っている
    { id: 'p', title: 'P', status: 'review', worktreePath: tmp, branch: 'p', overlapHold: { with: 'x', at: 123, files: ['a.js'], pending: { prompt: '待っていた指示', attachments: att } } },
    // 動いている途中で止めて待たせた（会話あり）: 同じ会話の続きから
    { id: 's', title: 'S', status: 'review', worktreePath: tmp, branch: 's', sessionId: 'sess-1', overlapHold: { with: 'x', at: 124, files: ['a.js'], stopped: true } },
    // 動いていなかったときに待たせた: 渡すものがないので、待つのをやめるだけ
    { id: 'n', title: 'N', status: 'review', worktreePath: tmp, branch: 'n', overlapHold: { with: 'x', at: 125, files: ['a.js'] } },
  ];
  fs.writeFileSync(file, JSON.stringify({ cards }));
  const store = new Store(file);
  const agents = new AgentManager(store, { mcpScript: path.join(__dirname, '..', 'src', 'permission-mcp.js'), mcpDir: path.join(tmp, 'data', 'mcp'), nodeBin: process.execPath });
  try {
    const [p, s, n] = ['p', 's', 'n'].map((id) => store.card(id));
    for (const c of [p, s, n]) {
      assert.ok(!('overlapHold' in c), `${c.id} から待たせた印を外す`);
      assert.strictEqual(c.status, 'review', `${c.id} は自動では動かさない`);
    }
    assert.deepStrictEqual(p.interrupted, { at: 123, kind: 'queued', reason: 'overlap', prompt: '待っていた指示', attachments: att }, '待っていた指示と添付を、再開で渡せるように残す');
    assert.strictEqual(s.interrupted.kind, 'running');
    assert.match(s.interrupted.prompt, /中断したところから作業を続けてください/, '同じ会話の続きから再開する');
    assert.ok(!n.interrupted, '渡すものがなければ中断にしない');
    assert.deepStrictEqual(agents.interruptedCards().map((c) => c.id).sort(), ['p', 's'], '「再開」の一覧に出る');
  } finally {
    await agents.shutdown(1000).catch(() => {});
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('「すべて再開」は、重なりで待たせていたタスクを入れず、カードの「再開」でだけ動かす', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'worktree-kanban-overlap-resume-'));
  const file = path.join(tmp, 'data', 'board.json');
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const att = [{ name: 'shot.png', path: path.join(tmp, 'shot.png') }];
  const cards = [
    // 前の版で重なりのために待たせていたタスク
    { id: 'hold', title: 'H', status: 'review', worktreePath: tmp, branch: 'h', overlapHold: { with: 'x', at: 1, files: ['a.js'], pending: { prompt: '待っていた指示', attachments: att } } },
    // アプリの終了で中断されたタスク（待機中だった）
    { id: 'quit', title: 'Q', status: 'queued', worktreePath: tmp, branch: 'q', pendingPrompt: '終了で止まった指示' },
  ];
  fs.writeFileSync(file, JSON.stringify({ cards }));
  const store = new Store(file);
  const agents = new AgentManager(store, { mcpScript: path.join(__dirname, '..', 'src', 'permission-mcp.js'), mcpDir: path.join(tmp, 'data', 'mcp'), nodeBin: process.execPath });
  // 実際にエージェントは動かさず、渡そうとした指示だけ覚える
  const sent = [];
  agents.enqueue = (c, prompt, attachments) => sent.push({ id: c.id, prompt, attachments });
  try {
    assert.deepStrictEqual(agents.interruptedCards().map((c) => c.id).sort(), ['hold', 'quit'], 'どちらも中断の一覧には出る');
    assert.strictEqual(agents.resumeAll(), 1, '件数に、重なりで待たせていたタスクを数えない');
    assert.deepStrictEqual(sent.map((x) => x.id), ['quit'], '「すべて再開」で動かすのは、アプリの終了で中断されたタスクだけ');
    assert.ok(store.card('hold').interrupted, '重なりで待たせていたタスクは、中断のまま残す');
    agents.resume('hold');
    assert.deepStrictEqual(sent[1], { id: 'hold', prompt: '待っていた指示', attachments: att }, 'カードの「再開」なら、待っていた指示と添付で動かせる');
  } finally {
    await agents.shutdown(1000).catch(() => {});
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('待たせる途中でアプリが終わった（実行中・待機中のまま保存）タスクも、重なりの中断にして「すべて再開」に入れない', async () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'worktree-kanban-overlap-midstop-'));
  const file = path.join(tmp, 'data', 'board.json');
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const att = [{ name: 'shot.png', path: path.join(tmp, 'shot.png') }];
  const cards = [
    // 止めている途中で終わった: status は running のまま、overlapHold.stopped がある
    { id: 'run', title: 'R', status: 'running', worktreePath: tmp, branch: 'r', sessionId: 'sess-1', overlapHold: { with: 'x', at: 1, files: ['a.js'], stopped: true } },
    // 待機中のまま待たせる途中で終わった: 待っていた指示を渡し直す
    { id: 'que', title: 'U', status: 'queued', worktreePath: tmp, branch: 'u', overlapHold: { with: 'x', at: 2, files: ['a.js'], pending: { prompt: '待っていた指示', attachments: att } } },
    // ふつうに実行中のまま終わったタスク
    { id: 'quit', title: 'Q', status: 'running', worktreePath: tmp, branch: 'q', sessionId: 'sess-2' },
  ];
  fs.writeFileSync(file, JSON.stringify({ cards }));
  const store = new Store(file);
  const agents = new AgentManager(store, { mcpScript: path.join(__dirname, '..', 'src', 'permission-mcp.js'), mcpDir: path.join(tmp, 'data', 'mcp'), nodeBin: process.execPath });
  const sent = [];
  agents.enqueue = (c, prompt, attachments) => sent.push({ id: c.id, prompt, attachments });
  try {
    const [run, que, quit] = ['run', 'que', 'quit'].map((id) => store.card(id));
    for (const c of [run, que]) {
      assert.ok(!('overlapHold' in c), `${c.id} から待たせた印を外す`);
      assert.strictEqual(c.interrupted.reason, 'overlap', `${c.id} は重なりで待たせていた中断にする`);
      assert.ok(c.status !== 'running' && c.status !== 'queued', `${c.id} は自動では動かさない`);
    }
    assert.strictEqual(run.interrupted.kind, 'running');
    assert.deepStrictEqual([que.interrupted.kind, que.interrupted.prompt, que.interrupted.attachments], ['queued', '待っていた指示', att], '待っていた指示と添付を渡し直す');
    assert.ok(quit.interrupted && !quit.interrupted.reason, 'ふつうの中断には印を付けない');
    assert.strictEqual(agents.resumeAll(), 1, '「すべて再開」の件数は、ふつうの中断だけ');
    assert.deepStrictEqual(sent.map((x) => x.id), ['quit']);
    agents.resume('que');
    assert.deepStrictEqual(sent[1], { id: 'que', prompt: '待っていた指示', attachments: att }, 'カードの「再開」なら動かせる');
  } finally {
    await agents.shutdown(1000).catch(() => {});
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
