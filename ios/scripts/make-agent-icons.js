#!/usr/bin/env node
// PC 版のエージェントのアイコン（renderer/icons.js）を、iOS の画像アセット（SVG のテンプレート画像）に書き出す。
// 会話の吹き出しの頭に出す。PC 版のアイコンを直したら、これをもう一度動かす。
//   node ios/scripts/make-agent-icons.js
const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..', '..');
const icons = require(path.join(root, 'renderer', 'icons.js'));
const out = path.join(root, 'ios', 'App', 'Resources', 'Assets.xcassets', 'AgentIcons');

// エージェント ID ごとのアイコンと、知らないエージェントに使う bot
const names = { ...Object.fromEntries(Object.entries(icons.AGENT_ICON)), bot: 'bot' };

fs.rmSync(out, { recursive: true, force: true });
fs.mkdirSync(out, { recursive: true });
fs.writeFileSync(path.join(out, 'Contents.json'), JSON.stringify({ info: { author: 'xcode', version: 1 }, properties: { 'provides-namespace': true } }, null, 2) + '\n');

for (const [id, iconName] of Object.entries(names)) {
  const html = icons.icon(iconName);
  if (!html) throw new Error(`アイコンがありません: ${iconName}`);
  const inner = html.replace(/^<svg[^>]*>/, '').replace(/<\/svg>$/, '');
  // PC 版の .ic と同じ線の太さ（2）で描く
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="#000" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">${inner.replace(/currentColor/g, '#000')}</svg>\n`;
  const dir = path.join(out, `${id}.imageset`);
  fs.mkdirSync(dir);
  fs.writeFileSync(path.join(dir, `${id}.svg`), svg);
  const contents = {
    images: [{ filename: `${id}.svg`, idiom: 'universal' }],
    info: { author: 'xcode', version: 1 },
    properties: { 'preserves-vector-representation': true, 'template-rendering-intent': 'template' },
  };
  fs.writeFileSync(path.join(dir, 'Contents.json'), JSON.stringify(contents, null, 2) + '\n');
}
console.log(`${Object.keys(names).length} 個のアイコンを書き出しました: ${path.relative(root, out)}`);
