#!/usr/bin/env node
// 列の振り分けの「Node での答え」を作る（Fixtures/board-golden.json）。
// PC 版と同じ JS（renderer/・mobile/assets/）を Node の require で読み、iOS と同じつなぎ（bridge.js）を通して求める。
// iOS のテスト（BoardRulesTests）は、同じ入力を JavaScriptCore で動かした結果がこれと一致するかを確かめる。
//   node ios/scripts/board-rules-golden.js          … 答えを書き直す
//   node ios/scripts/board-rules-golden.js --check  … 今の JS で作った答えが、書いてあるものと同じかだけを確かめる
'use strict';
const fs = require('fs');
const path = require('path');
const vm = require('vm');

const repo = path.join(__dirname, '..', '..');
const fixtures = path.join(repo, 'ios', 'KanbanCore', 'Tests', 'KanbanCoreTests', 'Fixtures');

globalThis.I18n = require(path.join(repo, 'renderer', 'i18n.js')); // Node では locales/ も読む
globalThis.BoardColumns = require(path.join(repo, 'renderer', 'board-columns.js'));
globalThis.DiffParse = require(path.join(repo, 'renderer', 'diff-parse.js'));
globalThis.BoardModel = require(path.join(repo, 'mobile', 'assets', 'board-model.js'));
globalThis.MobileChat = require(path.join(repo, 'mobile', 'assets', 'chat-model.js'));
const bridgeFile = path.join(repo, 'ios', 'KanbanCore', 'Sources', 'KanbanCore', 'Resources', 'bridge.js');
vm.runInThisContext(fs.readFileSync(bridgeFile, 'utf8'), { filename: bridgeFile });
const B = globalThis.KanbanBridge;

const cases = JSON.parse(fs.readFileSync(path.join(fixtures, 'board-cases.json'), 'utf8'));
const golden = cases.map((c) => {
  B.setLanguage(c.language);
  const cards = JSON.stringify(c.cards);
  const config = c.config == null ? '' : JSON.stringify(c.config);
  return { name: c.name, language: c.language, layout: JSON.parse(B.layout(cards, config)), places: JSON.parse(B.places(cards, config)) };
});
B.setLanguage('ja');

const text = JSON.stringify(golden, null, 1) + '\n';
const out = path.join(fixtures, 'board-golden.json');
if (process.argv.includes('--check')) {
  const now = fs.existsSync(out) ? fs.readFileSync(out, 'utf8') : '';
  if (now !== text) {
    console.error('board-golden.json is out of date. Run: node ios/scripts/board-rules-golden.js');
    process.exit(1);
  }
  console.log('board-golden.json is up to date');
} else {
  fs.writeFileSync(out, text);
  console.log(`wrote ${path.relative(process.cwd(), out)} (${golden.length} cases)`);
}
