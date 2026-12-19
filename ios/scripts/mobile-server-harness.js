#!/usr/bin/env node
// iOS の HTTPTransport（KanbanCore。Cloudflare 経由の通信）のテストで使う、本物の MobileServer（src/mobile-server.js）。
// PC 版のコードはそのまま使い、invoke（ボードの操作）だけを作り物にする。トンネルは使わず 127.0.0.1 で待ち受ける。
//
// 起動すると、1行目に {"port":…,"pairCode":"…"} を出す。
// 標準入力に1行ずつ命令を送れる。
//   code   → 新しいペアリングコードを出す（{"pairCode":"…"}）
//   clear  → つないだ端末を全部消す（トークンが無効になる）（{"cleared":N}）
//   quit   → 終わる
//
// 作り物の操作:
//   board:get    日本語のボードを返す
//   card:logs    日本語の会話を返す
//   card:start   board:changed と card:log を出してから返事をする
//   card:stop    ホストの言葉でエラーを返す
//   card:merge   スマホ用の API では使えない（MobileServer が 403 で断る）
'use strict';

const path = require('path');
const readline = require('readline');
const { MobileServer } = require(path.join(__dirname, '..', '..', 'src', 'mobile-server.js'));

let rev = 1;
function board() {
  return {
    settings: { repoPath: '/Users/demo/work/shop-app', remotePairTokens: ['secret-should-be-removed'] },
    repoTabs: [{ path: '/Users/demo/work/shop-app', name: 'shop-app' }],
    rev,
    cards: [
      { id: 'c1', title: 'ログイン画面を作る', status: 'running' },
      { id: 'c2', title: '決済の不具合を直す🙂', status: 'review' },
    ],
    inbox: [],
  };
}

let server = null;

async function invoke(channel, arg) {
  switch (channel) {
    case 'board:get':
      return board();
    case 'card:logs':
      return [{ type: 'user', text: 'ログイン画面を作ってください' }, { type: 'assistant', text: '了解しました。' }];
    case 'card:start':
      rev += 1;
      server.broadcast('board:changed', board());
      server.broadcast('card:log', { id: arg || 'c1', entry: { type: 'assistant', text: '始めました。次は「テスト」を書きます' } });
      server.broadcast('terminal:data', { id: 't1', data: '読み捨てる' });
      return { started: true };
    case 'card:stop':
      throw new Error('実行中ではないので止められません');
    default:
      return null;
  }
}

async function main() {
  server = new MobileServer({ invoke, appVersion: '0.3.0', pollWaitMs: 2000 });
  const st = await server.start(0);
  const { code } = server.refreshPairCode();
  process.stdout.write(JSON.stringify({ port: st.port || server.port, pairCode: code }) + '\n');
  const rl = readline.createInterface({ input: process.stdin });
  rl.on('line', (line) => {
    const cmd = line.trim();
    if (cmd === 'code') {
      process.stdout.write(JSON.stringify({ pairCode: server.refreshPairCode().code }) + '\n');
    } else if (cmd === 'clear') {
      const ids = server.devices.map((d) => d.id);
      server.removeDevices(ids);
      process.stdout.write(JSON.stringify({ cleared: ids.length }) + '\n');
    } else if (cmd === 'quit') {
      process.exit(0);
    }
  });
  rl.on('close', () => process.exit(0));
}

main().catch((e) => {
  process.stderr.write(String((e && e.stack) || e) + '\n');
  process.exit(1);
});
