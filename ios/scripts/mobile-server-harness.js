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
//   card:merge   c2 を main にマージしたことにする（{ merged: true, target }）
//   card:pr      c2 の PR を作ったことにする（{ url, created: true }）
//   card:discard スマホ用の API では使えない（MobileServer が 403 で断る）
//   gallery:list c2 の成果物を 2 つ返す（画像と、大きすぎる動画）
//   gallery:read 画像は 1x1 の PNG（base64）、動画は tooBig
'use strict';

const path = require('path');
const readline = require('readline');
const { MobileServer } = require(path.join(__dirname, '..', '..', 'src', 'mobile-server.js'));

// 1x1 の PNG
const PNG_1X1 = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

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
    case 'gallery:list':
      return {
        items: arg === 'c2'
          ? [
              { id: 'c2|file|docs/shot.png', cardId: 'c2', name: 'shot.png', path: 'docs/shot.png', kind: 'image', mediaType: 'image/png', at: 2000, size: 68 },
              { id: 'c2|file|docs/demo.mp4', cardId: 'c2', name: 'demo.mp4', path: 'docs/demo.mp4', kind: 'video', mediaType: 'video/mp4', at: 1000, size: null },
            ]
          : [],
        cards: [],
        truncated: false,
      };
    case 'gallery:read':
      if (arg === 'c2|file|docs/shot.png') return { mediaType: 'image/png', kind: 'image', size: 68, data: PNG_1X1 };
      if (arg === 'c2|file|docs/demo.mp4') return { mediaType: 'video/mp4', kind: 'video', size: 48000000, tooBig: true };
      throw new Error('ファイルが見つかりません');
    case 'card:merge':
      return { merged: true, target: (arg && arg.target) || 'main' };
    case 'card:pr':
      return { url: 'https://github.com/demo/shop-app/pull/7', created: true };
    case 'card:stop':
      throw new Error('実行中ではないので止められません');
    default:
      return null;
  }
}

async function main() {
  server = new MobileServer({ invoke, appVersion: '0.3.0', pollWaitMs: 2000, pcId: 'harness-pc' });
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
