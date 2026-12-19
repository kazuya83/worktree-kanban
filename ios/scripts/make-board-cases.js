#!/usr/bin/env node
// 列の振り分けを PC 版の JS とくらべるテストの入力（Fixtures/board-cases.json）を作る。
// 入力を変えたいときはこのファイルを直して node ios/scripts/make-board-cases.js を実行し、
// そのあと node ios/scripts/board-rules-golden.js で Node での答えを作り直す。
'use strict';
const fs = require('fs');
const path = require('path');

const T = 1765000000000;
const base = { repoPath: '/r/shop', agent: 'claude', createdAt: T };
let n = 0;
const card = (o) => ({ ...base, id: `c${++n}`, title: `task ${n}`, createdAt: T + n * 1000, ...o });

const cards = [
  card({ status: 'todo' }),
  card({ status: 'queued' }),
  card({ status: 'running' }),
  card({ status: 'running', permissions: [{ id: 'p1', toolName: 'Bash', summary: 'npm test', detail: '{}', at: T }] }),
  card({ status: 'running', questions: [{ id: 'q1', questions: [{ question: 'Which?', options: [{ label: 'A' }] }], at: T }] }),
  card({ status: 'running', bgWaiting: true }),
  card({ status: 'review' }),
  card({ status: 'review', awaitingReply: true }),
  card({ status: 'review', conflict: { files: ['a.js'] } }),
  card({ status: 'review', specState: 'pending', specQuestions: [{ question: 'Q?' }] }),
  card({ status: 'review', planGate: { state: 'pending', text: 'plan' } }),
  card({ status: 'review', subtaskProposal: { items: [{ title: 'x' }] } }),
  card({ status: 'review', prUrl: 'https://x/pr/1', prState: 'OPEN', prChecks: { state: 'FAILURE' } }),
  card({ status: 'review', prUrl: 'https://x/pr/2', prState: 'OPEN', prChecks: { state: 'PENDING' }, agent: 'codex' }),
  card({ status: 'review', title: 'Update docs for API', prReview: { items: [{ body: 'nit' }] } }),
  card({ status: 'failed' }),
  card({ status: 'review', interrupted: true }),
  card({ status: 'done', mergedInto: ['main'] }),
  card({ status: 'done', manualDone: true }),
  card({ status: 'done', prUrl: 'https://x/pr/3', prState: 'MERGED' }),
  card({ status: 'review', kind: 'chat', unread: true }),
  card({ status: 'todo', later: true }),
  card({ status: 'todo', proposal: { state: 'pending' } }),
  card({ id: 'parent', status: 'review', subtasks: { phase: 'run', merge: 'review', items: [{ cardId: 'kid', state: 'running' }] } }),
  card({ id: 'kid', status: 'review', worktreePath: '/w/kid', subtaskOf: { parent: 'parent' } }),
  // 手で動かした置き場所（しるしが今の状態と合うので、そのまま使う）
  card({ id: 'manual-ok', status: 'review', boardPlace: { col: 'review2', lane: 'main', sig: 'review|false|false|false|false|false|false|none|none|false' } }),
  // しるしが合わない（状態が変わった）ので、条件で振り分け直す
  card({ id: 'manual-stale', status: 'review', boardPlace: { col: 'review2', lane: 'main', sig: 'running|false|false|false|false|false|false|none|none|false' } }),
  card({ status: 'something-new' }),
  card({ status: 'running', relay: { waiting: true } }),
  card({ status: 'review', relay: { waiting: true } }),
];

const custom = {
  version: 1,
  columns: [
    { id: 'todo', name: 'Todo', description: 'not started', stage: 'todo', when: {}, next: ['running'] },
    { id: 'running', name: 'Doing', description: 'agent working', stage: 'running', when: {}, next: ['review'] },
    { id: 'attn', name: 'Needs you', description: 'waiting', stage: 'review', when: { needsYou: true }, next: ['review'] },
    { id: 'ci', name: 'CI', description: 'ci pending or failed', stage: 'review', when: { ci: ['pending', 'failure'] }, next: ['review'] },
    {
      id: 'review',
      name: 'Review',
      description: 'review',
      stage: 'review',
      when: {},
      next: ['done', 'review2'],
      lanes: [
        { id: 'codex', name: 'Codex', description: 'by codex', when: { agents: ['codex'] } },
        { id: 'docs', name: 'Docs', description: 'docs', when: { titleIncludes: ['docs', 'README'] } },
        { id: 'rest', name: 'Rest', description: 'others', when: {} },
      ],
    },
    { id: 'review2', name: 'Second look', description: 'second review', stage: 'review', when: { reviewComments: true }, next: ['done'] },
    { id: 'merged', name: 'Merged', description: 'merged', stage: 'done', when: { merged: true }, next: [] },
    { id: 'done', name: 'Done', description: 'done', stage: 'done', when: {}, next: ['review'] },
  ],
};

// 形の合わない設定（cleanConfig が直す・捨てる）
const messy = {
  columns: [
    { id: 'bad id!', name: '  Todo  ', description: 'x', stage: 'todo', when: { failed: 'yes', pr: ['open', 'nope'] }, next: ['bad id!', 'missing'] },
    { id: 'todo', name: 'Dup', description: 'x', stage: 'nope', when: {} },
    { id: 'run', name: 'Run', description: 'x', stage: 'running', when: { agents: 'CODEX' } },
    null,
    { id: 'rev', name: 'Rev', description: 'x', stage: 'review', lanes: [{ id: 'a', name: 'A', when: { failed: true } }, { id: 'a', name: 'B' }] },
    { id: 'done', name: 'Done', description: 'x', stage: 'done' },
  ],
};

const cases = [
  { name: 'default-ja', language: 'ja', config: null, cards },
  { name: 'default-en', language: 'en', config: null, cards },
  { name: 'custom-ja', language: 'ja', config: custom, cards },
  { name: 'custom-en', language: 'en', config: custom, cards },
  { name: 'messy-ja', language: 'ja', config: messy, cards },
  { name: 'empty', language: 'ja', config: { columns: [] }, cards: [] },
];

const out = path.join(__dirname, '..', 'KanbanCore', 'Tests', 'KanbanCoreTests', 'Fixtures', 'board-cases.json');
fs.writeFileSync(out, JSON.stringify(cases, null, 1) + '\n');
console.log(`wrote ${path.relative(process.cwd(), out)} (${cases.length} cases)`);
