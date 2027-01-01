import { test, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import { money, logout, get, getCsrf, setCsrf, onUnauthorized } from '../src/api.js';

const originalFetch = globalThis.fetch;
afterEach(() => {
  globalThis.fetch = originalFetch;
  onUnauthorized(null);
  setCsrf('');
});

test('按十进制字符串保留 numeric(28,8) 精度', () => {
  assert.equal(money('1234567890.00000001', 'CNY'), '1,234,567,890.00000001 CNY');
  assert.equal(money('99999999999999999999.99999999'), '99,999,999,999,999,999,999.99999999');
  assert.equal(money('-0.00000001'), '-0.00000001');
  assert.equal(money('1000.12000000'), '1,000.12');
  assert.equal(money('0'), '0.00');
  assert.equal(money(null), '—');
});

test('退出失败后保留令牌，重试成功后清除', async () => {
  setCsrf('current');
  for (const status of [403, 503, 200, 0]) {
    globalThis.fetch = async () => {
      if (!status) throw new Error('offline');
      return new Response('invalid', { status });
    };
    await assert.rejects(logout(), { status: status === 200 ? 502 : status });
    assert.equal(getCsrf(), 'current');
  }
  globalThis.fetch = async (url, options) => {
    assert.equal(url, '/api/admin/logout');
    assert.equal(options.method, 'POST');
    assert.equal(options.headers['X-CSRF-Token'], 'current');
    return Response.json({ status: 'signed_out' });
  };
  await logout();
  assert.equal(getCsrf(), '');
});

test('旧会话的迟到响应不影响新会话，当前会话 401 触发退出', async () => {
  onUnauthorized(() => setCsrf(''));
  setCsrf('old');
  globalThis.fetch = async () => new Response('', { status: 401 });
  const late = get('channels');
  setCsrf('new');
  await assert.rejects(late);
  assert.equal(getCsrf(), 'new');
  await assert.rejects(logout(), { status: 401 });
  assert.equal(getCsrf(), '');
});

test('管理请求并发不超过两个，排队期间切换会话丢弃旧操作', async () => {
  setCsrf('before');
  const sent = [];
  const release = [];
  globalThis.fetch = (url) => {
    sent.push(url);
    return new Promise(resolve => release.push(() => resolve(Response.json([]))));
  };
  const first = get('channels');
  const second = get('aliases');
  const queued = get('channel-models');
  assert.equal(sent.length, 2);
  release.shift()();
  await first;
  assert.equal(sent.length, 3);
  const stale = logout();
  setCsrf('after');
  const results = Promise.allSettled([second, queued, stale]);
  for (const finish of release) finish();
  for (const result of await results) {
    assert.equal(result.status, 'rejected');
    assert.equal(result.reason.code, 'unauthenticated');
  }
  assert.equal(sent.length, 3);
  assert.equal(getCsrf(), 'after');
});
