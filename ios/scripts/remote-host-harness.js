#!/usr/bin/env node
// iOS の SSHTransport（KanbanSSH）のテストで使う、本物の RemoteHost（src/remote.js）。
// PC 版のコードはそのまま使い、invoke（ボードの操作）だけを作り物にする。
//
// 起動すると、1行目に {"port":…,"choppyPort":…,"pairCode":"…"} を出す。
//   port       : RemoteHost の待ち受け（127.0.0.1）
//   choppyPort : RemoteHost の手前に置いた中継。ホストからの返事を 1〜7 バイトずつに切って送る
//                （日本語の UTF-8 が途中で切れて届く場面を作る）
// 標準入力に1行ずつ命令を送れる。
//   code   → 新しい6桁のコードを出す（{"pairCode":"…"}）
//   clear  → ペアを全部破棄する（トークンが無効になる）
//   quit   → 終わる
//
// 作り物の操作:
//   board:get    日本語の長いボードを返す
//   card:start   board:changed と card:log を出してから返事をする（イベントが返事の前に割り込む）
//   card:diff    0.3 秒待ってから返事をする（あとから送った操作の返事が先に届く）
//   card:logs    日本語の会話を返す
//   card:merge   返事をせずに、つながっている接続を全部切る（途中の切断）
//   card:stop    ホストの言葉でエラーを返す
'use strict';

const net = require('net');
const path = require('path');
const readline = require('readline');
const { RemoteHost } = require(path.join(__dirname, '..', '..', 'src', 'remote.js'));

const longText = 'ボードの説明：日本語の文字は UTF-8 で 3 バイトになる。絵文字🙂は 4 バイト。'.repeat(200);

function board(rev = 1) {
  return {
    settings: { repoPath: '/Users/demo/work/shop-app', remotePairTokens: ['secret-should-be-removed'] },
    repoTabs: [{ path: '/Users/demo/work/shop-app', name: 'shop-app' }],
    rev,
    cards: [
      { id: 'c1', title: 'ログイン画面を作る', status: 'running', prompt: longText },
      { id: 'c2', title: '決済の不具合を直す🙂', status: 'waiting', prompt: 'カードの決済で、合計がずれる' },
    ],
    inbox: [],
  };
}

const logs = [
  { type: 'user', text: 'ログイン画面を作ってください' },
  { type: 'assistant', text: `了解しました。${longText}` },
];

let host = null;

async function invoke(channel, arg) {
  switch (channel) {
    case 'board:get':
      return board(1);
    case 'card:logs':
      return logs;
    case 'card:start':
      host.broadcast('board:changed', board(2));
      host.broadcast('card:log', { id: (arg && arg.id) || 'c1', entry: { type: 'assistant', text: '始めました。次は「テスト」を書きます' } });
      host.broadcast('terminal:data', { id: 't1', data: 'v1.0 では読み捨てる' });
      return { started: true };
    case 'card:diff':
      await new Promise((r) => setTimeout(r, 300));
      return { diff: 'diff --git a/こんにちは.txt b/こんにちは.txt' };
    case 'card:merge':
      setTimeout(() => {
        for (const s of [...host.clients]) s.destroy();
      }, 20);
      return new Promise(() => {});
    case 'card:stop':
      throw new Error('このタスクは動いていません');
    default:
      return null;
  }
}

// ホストからの返事を細かく切って送る中継
function startChoppyRelay(targetPort) {
  return new Promise((resolve) => {
    const server = net.createServer((client) => {
      const upstream = net.connect({ host: '127.0.0.1', port: targetPort });
      const queue = [];
      let sending = false;
      let size = 1;
      let upstreamEnded = false;
      const pump = () => {
        if (sending) return;
        sending = true;
        const step = () => {
          if (client.destroyed) return;
          if (!queue.length) {
            sending = false;
            if (upstreamEnded) client.end();
            return;
          }
          const buf = queue[0];
          const n = Math.min(size, buf.length);
          size = (size % 7) + 1;
          client.write(buf.subarray(0, n));
          if (n === buf.length) queue.shift();
          else queue[0] = buf.subarray(n);
          setImmediate(step);
        };
        step();
      };
      upstream.on('data', (d) => {
        queue.push(Buffer.from(d));
        pump();
      });
      upstream.on('end', () => {
        upstreamEnded = true;
        pump();
      });
      upstream.on('close', () => {
        upstreamEnded = true;
        pump();
      });
      upstream.on('error', () => client.destroy());
      client.on('data', (d) => upstream.write(d));
      client.on('close', () => upstream.destroy());
      client.on('error', () => upstream.destroy());
    });
    server.listen(0, '127.0.0.1', () => resolve(server.address().port));
  });
}

async function main() {
  host = new RemoteHost({ invoke, port: 0, pcId: 'harness-pc' });
  host.on('error', () => {});
  const status = await host.start(0);
  const choppyPort = await startChoppyRelay(status.port);
  process.stdout.write(`${JSON.stringify({ port: status.port, choppyPort, pairCode: status.pairCode })}\n`);

  const rl = readline.createInterface({ input: process.stdin });
  rl.on('line', (line) => {
    const cmd = line.trim();
    if (cmd === 'code') {
      const { pairCode } = host.refreshPairCode();
      process.stdout.write(`${JSON.stringify({ pairCode })}\n`);
    } else if (cmd === 'clear') {
      host.clearPairs();
      process.stdout.write(`${JSON.stringify({ cleared: true })}\n`);
    } else if (cmd === 'quit') {
      process.exit(0);
    }
  });
  // テストのプロセスが終わったら（標準入力が閉じたら）終わる
  rl.on('close', () => process.exit(0));
}

main().catch((err) => {
  process.stderr.write(`${(err && err.stack) || err}\n`);
  process.exit(1);
});
