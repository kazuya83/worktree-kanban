// カードの「人の作業」欄とヘッダーのチェックボックスの見た目: 全体の input { width: 100% } を打ち消している
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const css = fs.readFileSync(path.join(__dirname, '..', 'renderer', 'styles.css'), 'utf8');
const rule = (sel) => {
  const m = css.match(new RegExp('^' + sel.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + ' *\\{([^}]*)\\}', 'm'));
  return m ? m[1] : '';
};

test('人の作業欄: チェックボックスは幅を固定して縮まず、文は折り返せる', () => {
  const input = rule('.card-human .ht-row input');
  assert.match(input, /width: *\d+px/, '幅を決める（全体の width:100% を使わない）');
  assert.match(input, /flex: *none/);
  const span = rule('.card-human .ht-row span');
  assert.match(span, /min-width: *0/);
  assert.match(span, /overflow-wrap: *anywhere/);
});

test('タスク詳細の「人がやること」: チェックボックスは幅を固定して縮まず、文は折り返せて、補足は文の左端にそろう', () => {
  const input = rule('.ht-line input');
  assert.match(input, /width: *13px/, '幅を決める（全体の width:100% を使わない）');
  assert.match(input, /flex: *none/);
  const label = rule('.ht-line label');
  assert.match(label, /min-width: *0/);
  const text = rule('.ht-text');
  assert.match(text, /min-width: *0/);
  assert.match(text, /overflow-wrap: *anywhere/);
  // 補足の左端 = チェックボックス（13px）+ 間隔（6px）
  assert.match(rule('.ht-detail'), /margin-left: *19px/);
  assert.match(rule('.ht-del'), /flex: *none/);
});

test('スプリントの「完了」切り替え: タブと同じ形のボタンで、押した状態の見た目がある', () => {
  assert.match(rule('.cy-toggle-done'), /white-space: *nowrap/);
  assert.match(css, /\.cy-item\.active \{/);
  assert.match(rule('.cy-new'), /min-height: *28px/);
});

test('検索の範囲のプルダウン: 全体の select { width: 100% } を打ち消して、入力欄をつぶさない', () => {
  const sel = rule('.search-bar .search-scope');
  assert.match(sel, /width: *auto/);
  assert.match(sel, /flex: *none/);
});
