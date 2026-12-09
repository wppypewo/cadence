/** 本機 HTTP 邊界：惡意網站不能借使用者的瀏覽器改寫 cadence。 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { guardLocalRequest, serve } from '../src/server.mjs';

function req({
  method = 'GET', host = '127.0.0.1:4173', origin = null,
  type = null, port = 4173,
} = {}) {
  return {
    method,
    headers: {
      host,
      ...(origin ? { origin } : {}),
      ...(type ? { 'content-type': type } : {}),
    },
    socket: { localPort: port },
  };
}

test('只接受本機 Host，POST 同時要求 JSON 與同源 Origin', () => {
  assert.doesNotThrow(() => guardLocalRequest(req()));
  assert.doesNotThrow(() => guardLocalRequest(req({ host: 'localhost:4173' })));
  assert.doesNotThrow(() => guardLocalRequest(req({
    method: 'POST', type: 'application/json; charset=utf-8', origin: 'http://127.0.0.1:4173',
  })));
  // 沒有 Origin 的本機 CLI 仍能寫；application/json 已經讓瀏覽器跨站 simple request 走不進來。
  assert.doesNotThrow(() => guardLocalRequest(req({ method: 'POST', type: 'application/json' })));

  assert.throws(
    () => guardLocalRequest(req({ host: 'evil.example' })),
    (err) => err.status === 403 && /本機/.test(err.message),
  );
  assert.throws(
    () => guardLocalRequest(req({ method: 'POST', type: 'text/plain' })),
    (err) => err.status === 415,
  );
  assert.throws(
    () => guardLocalRequest(req({
      method: 'POST', type: 'application/json', origin: 'https://evil.example',
    })),
    (err) => err.status === 403 && /跨站/.test(err.message),
  );
  assert.throws(
    () => guardLocalRequest(req({
      method: 'POST', type: 'application/json', origin: 'https://127.0.0.1:4173',
    })),
    (err) => err.status === 403,
  );
});

test('真正啟動 HTTP 後，首頁、讀取與寫入路由可用，未知路徑回 404', async () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'cadence-server-'));
  mkdirSync(path.join(dir, 'bank'), { recursive: true });
  writeFileSync(path.join(dir, 'bank', 'cards.json'), JSON.stringify([{
    id: 'v:test', kind: 'vocab-recall', mode: 'self', level: 'A2', freq: 1,
    tags: ['test'], answer: '測試', accept: null, front: { word: 'test', gloss: '測試' },
  }]));
  const app = await serve({ port: 0, dataDir: dir });
  const base = `http://127.0.0.1:${app.port}`;
  try {
    const home = await fetch(`${base}/`);
    assert.equal(home.status, 200);
    assert.match(home.headers.get('content-type'), /text\/html/);

    const summary = await fetch(`${base}/api/summary`);
    assert.equal(summary.status, 200);
    assert.equal((await summary.json()).totalCards, 1);

    const settings = await fetch(`${base}/api/settings`, {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ dailyNewLimit: 12 }),
    });
    assert.equal(settings.status, 200);
    assert.equal((await settings.json()).dailyNewLimit, 12);

    const badge = await fetch(`${base}/api/queue-status?levels=B1`);
    assert.equal(badge.status, 200);
    assert.deepEqual(await badge.json(), { remaining: { due: 0 } });

    const batch = await (await fetch(`${base}/api/queue`)).json();
    const review = await fetch(`${base}/api/review`, {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ cardId: batch.cards[0].id, rating: 3 }),
    });
    assert.equal(review.status, 200);
    const counters = await fetch(`${base}/api/queue-status?kinds=vocab-recall&budget=1`);
    assert.equal(counters.status, 200);
    assert.deepEqual(await counters.json(), { remaining: { due: 0 }, newToday: 1, newLimit: 12 });
    const stats = await (await fetch(`${base}/api/stats`)).json();
    const tomorrow = new Date();
    tomorrow.setDate(tomorrow.getDate() + 1);
    const expected = stats.upcoming.days.find((d) => d.day === tomorrow.toLocaleDateString('sv'))?.count ?? 0;
    const tomorrowCount = await fetch(`${base}/api/queue-status?day=tomorrow`);
    assert.equal(tomorrowCount.status, 200);
    assert.deepEqual(await tomorrowCount.json(), { remaining: { due: expected } });

    assert.equal((await fetch(`${base}/api/not-found`)).status, 404);
  } finally {
    await new Promise((resolve) => app.server.close(resolve));
    app.store.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('請求本身寫錯時回 4xx 與可讀的錯誤訊息，不是 500 或斷線', async () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), 'cadence-server-'));
  mkdirSync(path.join(dir, 'bank'), { recursive: true });
  writeFileSync(path.join(dir, 'bank', 'cards.json'), JSON.stringify([{
    id: 'v:test', kind: 'vocab-recall', mode: 'self', level: 'A2', freq: 1,
    tags: ['test'], answer: '測試', accept: null, front: { word: 'test', gloss: '測試' },
  }]));
  const app = await serve({ port: 0, dataDir: dir });
  const base = `http://127.0.0.1:${app.port}`;
  try {
    // decodeURIComponent 遇到不完整的 %-序列會丟 URIError，以前落到 500
    const bad = await fetch(`${base}/api/verb/%E0%A4%A`);
    assert.equal(bad.status, 400);
    assert.match((await bad.json()).error, /編碼/);

    // 以前超過上限就 req.destroy()，客戶端只拿到 ECONNRESET
    const big = await fetch(`${base}/api/settings`, {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ pad: 'x'.repeat(200 * 1024) }),
    });
    assert.equal(big.status, 413);
    assert.match((await big.json()).error, /過大/);

    // 同一個 server 之後照常服務
    assert.equal((await fetch(`${base}/api/summary`)).status, 200);
  } finally {
    await new Promise((resolve) => app.server.close(resolve));
    app.store.close();
    rmSync(dir, { recursive: true, force: true });
  }
});
