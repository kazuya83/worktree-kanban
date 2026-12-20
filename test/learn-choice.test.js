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

// ---- ADR の下書き（settleAdrChoice）: マージキューに入れる前に片付ける ----
const pendingAdr = (c) => (c && c.adr && c.adr.state === 'pending' ? c.adr : null);
const createAdr = new Function('pendingAdr', 'card', 'readAdrChoice', 'run', 'api', 'adrSettled', `${fnSource('settleAdrChoice')}\nreturn settleAdrChoice;`);
const adrCard = (state = 'pending', id = 'd1') => ({ id: 'c1', adr: { id, title: 'T', body: 'B', state } });

function adrHarness({ cardNow = adrCard(), choice = { approve: true, title: 'T', body: 'B' }, fail = false } = {}) {
  const calls = [];
  const h = { cardNow, choice, fail, calls };
  const run = async (fn) => {
    try {
      return await fn();
    } catch {
      return undefined;
    }
  };
  const api = {
    settleAdr: async (id, p) => {
      calls.push([id, p]);
      if (h.fail) throw new Error('失敗');
      return { committed: true };
    },
  };
  h.settle = createAdr(pendingAdr, () => h.cardNow, () => h.choice, run, api, new Set());
  return h;
}

test('ADR を片付けたあとに学びの片付けが失敗してキューに入れ直しても、ADR を送り直さない', async () => {
  const shown = adrCard(); // 画面を開いたときのカード（下書きは承認待ちのまま）
  const h = adrHarness();
  assert.strictEqual(await h.settle(shown, 'm'), true);
  assert.strictEqual(h.calls.length, 1);
  // 学びの片付けが失敗した → ボードの更新が届く前に、もう一度「マージキューに入れる」
  assert.strictEqual(await h.settle(shown, 'm'), true);
  // ボードの更新が届いて、下書きが片付いたあとも送らない
  h.cardNow = adrCard('approved');
  assert.strictEqual(await h.settle(shown, 'm'), true);
  assert.strictEqual(h.calls.length, 1);
});

test('ADR の片付けに失敗したら false を返し、やり直すともう一度送る', async () => {
  const h = adrHarness({ fail: true });
  assert.strictEqual(await h.settle(adrCard(), 'm'), false);
  h.fail = false;
  assert.strictEqual(await h.settle(adrCard(), 'm'), true);
  assert.strictEqual(h.calls.length, 2);
});

test('ADR: 「今は決めない」、下書きがない、開いたあとに書き直された下書きは送らない', async () => {
  const later = adrHarness({ choice: null }); // readAdrChoice は「今は決めない」で何も返さない
  assert.strictEqual(await later.settle(adrCard(), 'm'), true);
  assert.deepStrictEqual(later.calls, []);
  const none = adrHarness();
  assert.strictEqual(await none.settle({ id: 'c1' }, 'm'), true);
  assert.deepStrictEqual(none.calls, []);
  const rewritten = adrHarness({ cardNow: adrCard('pending', 'd2') });
  assert.strictEqual(await rewritten.settle(adrCard(), 'm'), true);
  assert.deepStrictEqual(rewritten.calls, []);
});

test('マージキューに入れるときは、ADR も学びも片付けを送り直さない関数を通す', () => {
  const i = src.indexOf("$('mQueue').onclick");
  const block = src.slice(i, src.indexOf('api.queueMerge', i));
  assert.match(block, /settleAdrChoice\(c, 'm'\)/);
  assert.match(block, /settleLearnChoice\(c, 'm'\)/);
  assert.doesNotMatch(block, /api\.settleAdr\(/);
});

// ---- 「学び・ADR」タブは先頭から見せる ----
test('「学び・ADR」タブは開いたとき先頭から出し、提案が出ても下まで送らない', () => {
  const body = fnSource('renderDetailBody');
  const learn = body.slice(body.indexOf("state.tab === 'learn'"), body.indexOf("state.tab === 'progress'"));
  assert.match(learn, /drawLogActions\(c, true\);\s*\n\s*body\.scrollTop = 0;/);
  assert.match(fnSource('drawLogActions'), /state\.tab !== 'learn' && \(atBottom \|\| grew\)\) body\.scrollTop = body\.scrollHeight/);
});
