// マージ・PR の画面の「承認待ちの学んだこと」（learnChoiceHtml・settleLearnChoice）
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const src = fs.readFileSync(path.join(__dirname, '..', 'renderer', 'renderer.js'), 'utf8');

function fnSource(name) {
  const m = src.match(new RegExp(`^(?:async )?function ${name}\\(.*\\{\\n[\\s\\S]*?^\\}\\n`, 'm'));
  assert.ok(m, `${name} が見つかりません`);
  return m[0];
}

const tr = (key, vars) => (vars ? String(key).replace(/\{(\w+)\}/g, (m, k) => (k in vars ? String(vars[k]) : m)) : String(key));
const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
const pendingLearnings = (c) => ((c && c.learnings) || []).filter((x) => x.state === 'pending');

const create = new Function(
  'tr', 'esc', 'pendingLearnings', 'document', 'card', 'run', 'api', 'learnSettled',
  `${fnSource('learnChoiceHtml')}\n${fnSource('settleLearnChoice')}\nreturn { learnChoiceHtml, settleLearnChoice };`,
);

const pendingCard = () => ({ id: 'c1', learnings: [{ id: 'a', text: 'メモ1', state: 'pending' }, { id: 'b', text: 'メモ2', state: 'pending' }] });

// choice: 選んでいるラジオの値（null なら何も選んでいない）。cardNow: 今のボードのカード
function harness({ choice = 'add', cardNow = pendingCard(), fail = false } = {}) {
  const calls = [];
  const h = { choice, cardNow, fail, calls };
  const document = { querySelector: () => (h.choice ? { value: h.choice } : null) };
  const run = async (fn) => {
    try {
      return await fn();
    } catch {
      return undefined;
    }
  };
  const api = {
    settleLearnings: async (id, p) => {
      calls.push([id, p]);
      if (h.fail) throw new Error('失敗');
      return { added: [] };
    },
  };
  Object.assign(h, create(tr, esc, pendingLearnings, document, () => h.cardNow, run, api, new Set()));
  return h;
}

test('初めは「今は決めない」を選んでおき、「承認して足す」は選ばない', () => {
  const html = harness().learnChoiceHtml(pendingCard(), 'm');
  assert.match(html, /value="later" checked/);
  assert.doesNotMatch(html, /value="add" checked/);
  assert.doesNotMatch(html, /value="skip" checked/);
  assert.strictEqual(harness().learnChoiceHtml({ learnings: [] }, 'm'), '');
});

test('「今は決めない」や、何も選んでいないときは片付けない', async () => {
  for (const choice of ['later', null]) {
    const h = harness({ choice });
    assert.strictEqual(await h.settleLearnChoice(pendingCard(), 'm'), true);
    assert.deepStrictEqual(h.calls, []);
  }
});

test('「承認して足す」「見送る」は、承認待ちの提案をまとめて片付ける', async () => {
  const add = harness({ choice: 'add' });
  assert.strictEqual(await add.settleLearnChoice(pendingCard(), 'm'), true);
  assert.deepStrictEqual(add.calls, [['c1', { ids: ['a', 'b'], approve: true }]]);
  const skip = harness({ choice: 'skip' });
  assert.strictEqual(await skip.settleLearnChoice(pendingCard(), 'p'), true);
  assert.deepStrictEqual(skip.calls, [['c1', { ids: ['a', 'b'], approve: false }]]);
});

test('片付けたあとにマージ・PR が失敗してやり直しても、同じ提案を送り直さずに進める', async () => {
  const h = harness({ choice: 'add' });
  const stale = pendingCard(); // ダイアログを開いたときのカード（承認待ちのまま）
  assert.strictEqual(await h.settleLearnChoice(stale, 'm'), true);
  // ボードの更新が届く前にやり直す（今のカードもまだ承認待ちに見える）
  assert.strictEqual(await h.settleLearnChoice(stale, 'm'), true);
  assert.strictEqual(h.calls.length, 1);
  // ボードの更新が届いて片付いたあとも、送らない
  h.cardNow = { id: 'c1', learnings: stale.learnings.map((x) => ({ ...x, state: 'added' })) };
  assert.strictEqual(await h.settleLearnChoice(stale, 'm'), true);
  assert.strictEqual(h.calls.length, 1);
});

test('今のカードで片付いている提案は、古いカードで承認待ちでも送らない', async () => {
  const h = harness({ choice: 'add', cardNow: { id: 'c1', learnings: [{ id: 'a', state: 'dismissed' }, { id: 'b', text: 'メモ2', state: 'pending' }] } });
  assert.strictEqual(await h.settleLearnChoice(pendingCard(), 'm'), true);
  assert.deepStrictEqual(h.calls, [['c1', { ids: ['b'], approve: true }]]);
});

test('片付けに失敗したら false を返し、やり直すともう一度送る', async () => {
  const h = harness({ choice: 'add', fail: true });
  assert.strictEqual(await h.settleLearnChoice(pendingCard(), 'm'), false);
  h.fail = false;
  assert.strictEqual(await h.settleLearnChoice(pendingCard(), 'm'), true);
  assert.strictEqual(h.calls.length, 2);
  assert.deepStrictEqual(h.calls[1], ['c1', { ids: ['a', 'b'], approve: true }]);
});

test('画面を開いたあとに増えた提案は、見ていないので片付けない', async () => {
  const shown = pendingCard(); // 画面に出した提案は a・b
  const h = harness({ choice: 'add', cardNow: { id: 'c1', learnings: [...pendingCard().learnings, { id: 'c', text: 'あとから届いたメモ', state: 'pending' }] } });
  assert.strictEqual(await h.settleLearnChoice(shown, 'm'), true);
  assert.deepStrictEqual(h.calls, [['c1', { ids: ['a', 'b'], approve: true }]]);
  // 出した提案がもう片付いていて、増えた提案だけが承認待ちなら、何も送らない
  const only = harness({ choice: 'skip', cardNow: { id: 'c1', learnings: [{ id: 'a', state: 'added' }, { id: 'b', state: 'added' }, { id: 'c', text: 'x', state: 'pending' }] } });
  assert.strictEqual(await only.settleLearnChoice(shown, 'p'), true);
  assert.deepStrictEqual(only.calls, []);
});
