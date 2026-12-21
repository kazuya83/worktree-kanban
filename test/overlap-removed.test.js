// 「ファイルの重なり（衝突の予告）」は廃止した。前の版で保存したカードの項目・通知を読み込んでも、捨てて動く
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { Store, dropOverlapFields } = require('../src/store');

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
      assert.ok(!('overlaps' in c) && !('overlapAck' in c) && !('overlapHold' in c), `${c.id} から重なりの項目を外す`);
    }
    assert.strictEqual(store.data.cards[1].status, 'review', '待たせていたタスクは、待つのをやめるだけで動かさない');
    assert.deepStrictEqual(store.data.notifications.map((n) => n.id), ['n2'], '重なりの通知だけ捨てる');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('dropOverlapFields は壊れた値があっても止まらない', () => {
  assert.deepStrictEqual(dropOverlapFields([null, 1, { id: 'x', overlaps: [] }]), [null, 1, { id: 'x' }]);
  assert.strictEqual(dropOverlapFields(undefined), undefined);
});
