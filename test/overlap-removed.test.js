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
