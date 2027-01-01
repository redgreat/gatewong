// 仅由 Common Test 启动。Chrome 与 Node 通过匿名管道通信，不开放调试端口。
import { verifyJobs } from './jobs.mjs';
import { verifyOperations } from './operations.mjs';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [, , api, upstream] = process.argv;
if (!/^http:\/\/127\.0\.0\.1:\d+\/api\/admin\/$/.test(api) ||
    !/^http:\/\/127\.0\.0\.1:\d+$/.test(upstream)) throw new Error('Expected local test servers');

const executable = process.env.CHROME_BIN || (process.platform === 'darwin'
  ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' : 'google-chrome');
const profile = await mkdtemp(join(tmpdir(), 'gw-live-'));
const child = spawn(executable, [
  '--headless', '--disable-background-networking', '--disable-sync', '--no-first-run',
  '--no-proxy-server', '--user-data-dir=' + profile, '--remote-debugging-pipe'
], { stdio: ['ignore', 'ignore', 'ignore', 'pipe', 'pipe'] });

let seq = 0;
const pending = new Map();
function send(method, params = {}, sessionId) {
  const id = ++seq;
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject, method });
    child.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + '\0');
  });
}

let buffer = '';
let failedStatus;
child.stdio[4].setEncoding('utf8');
child.stdio[4].on('data', chunk => {
  const packets = (buffer + chunk).split('\0');
  buffer = packets.pop();
  for (const packet of packets) {
    const msg = JSON.parse(packet);
    if (msg.method === 'Runtime.bindingCalled' && msg.params.name === 'releaseUpstream') {
      console.log('release-upstream');
    }
    if (msg.method === 'Runtime.bindingCalled' && msg.params.name === 'advanceJobs'
        && ['schedule', 'retry', 'exhaust', 'recover', 'recompute'].includes(msg.params.payload)) {
      console.log('browser-jobs:' + msg.params.payload);
    }
    if (msg.method === 'Network.responseReceived') {
      const { url, status } = msg.params.response;
      if (status >= 500 && url.startsWith(api)) failedStatus = status;
    }
    if (msg.method === 'Page.javascriptDialogOpening') {
      const accept = msg.params.type === 'confirm' && /^(按上游账单确认采购金额|撤销 |轮换 )/.test(msg.params.message);
      send('Page.handleJavaScriptDialog', { accept }, msg.sessionId).catch(() => {});
    }
    const task = pending.get(msg.id);
    if (!task) continue;
    pending.delete(msg.id);
    if (msg.error) task.reject(new Error(task.method));
    else task.resolve(msg.result);
  }
});

// 此函数在真实管理台页面中执行。只返回测试步骤，密钥和会话始终留在浏览器中。
async function exercise(origin, operations, jobs) {
  let stage = '入口';
  const find = selector => document.querySelector(selector);
  const button = text => [...document.querySelectorAll('button')].find(b => b.textContent.trim() === text);
  const check = (ok, detail) => { if (!ok) throw new Error(detail); };
  async function wait(read, detail) {
    const deadline = Date.now() + 5000;
    do {
      const value = await read();
      if (value) return value;
      await new Promise(resolve => setTimeout(resolve, 40));
    } while (Date.now() < deadline);
    throw new Error(detail);
  }
  const el = selector => wait(() => find(selector), selector);
  async function click(text) {
    const b = await wait(() => {
      const node = text.startsWith('[') || text.startsWith('.') ? find(text) : button(text);
      return node && !node.disabled && node;
    }, text);
    b.click();
    await Promise.resolve();
  }
  function enter(input, value) {
    input.value = value;
    input.dispatchEvent(new Event('input', { bubbles: true }));
  }
  async function fill(selector, value) {
    enter(await el(selector), value);
  }
  async function choose(selector, text) {
    const option = await wait(() => [...document.querySelectorAll(selector + ' option')]
      .find(o => o.textContent.includes(text)), '选择 ' + text);
    option.selected = true;
    option.parentElement.dispatchEvent(new Event('change', { bubbles: true }));
  }
  const shown = (selector, text) => wait(() => [...document.querySelectorAll(selector)]
    .some(n => n.textContent.includes(text)), selector + ' ' + text);
  const toast = text => shown('.toast-item', text);
  const session = () => fetch('/api/admin/session', { cache: 'no-store' });
  async function login(password) {
    await fill('[autocomplete=username]', 'alice');
    await fill('[type=password]', password);
    await click('.login-btn');
  }
  try {
    stage = 'eadm 登录';
    await el('.login-form');
    check((await session()).status === 401, '未登录会话');
    await login('wrong');
    await el('.login-error');
    await login('test-password');
    await el('.account-trigger');
    await el('.table-scroll:not(.table-busy)');
    const user = await (await session()).json();
    check(user.role === 'admin' && user.csrf_token, '角色和 CSRF');
    const forbidden = await fetch('/api/admin/logout', { method: 'POST' });
    check(forbidden.status === 403 && (await session()).ok, '缺少 CSRF 时应保留会话');

    stage = '渠道配置';
    await fill('[placeholder=新增供应商名称]', 'Local provider');
    await click('新增供应商');
    await shown('.provider-list', 'Local provider');
    for (const [name, model] of [['Local channel', 'mock-1'], ['Backup channel', 'mock-2']]) {
      await click('新建渠道');
      await choose('.modal select', 'Local provider');
      await fill('.modal input[maxlength="100"]', name);
      await fill('.modal input[type=url]', origin);
      await fill('.modal input[type=password]', 'test-channel-key');
      await click('创建渠道');
      await el('.drawer');
      check(button('启用').disabled, '未探测不应允许启用');
      await click('探测连通性');
      await wait(() => !button('启用').disabled, '探测未通过');
      await click('启用');
      await shown('.drawer .status-link', '已启用');
      await fill('.drawer input[maxlength="200"]', model);
      await fill('.drawer label:nth-child(2) input[type=number]', '1200');
      await fill('.drawer label:nth-child(3) input[type=number]', '300');
      await click('添加模型');
      await shown('.drawer tbody', model);
      await wait(() => !button('探测连通性').disabled, '模型刷新');
      await click('.drawer-head button');
    }

    stage = '别名发布';
    await click('[aria-label=模型与路由]');
    await click('新增别名');
    await fill('.modal input', 'live-demo');
    await click('创建');
    await choose('.drawer select', 'mock-1');
    await click('添加线路');
    await choose('.drawer select', 'mock-2');
    await click('添加线路');
    await fill('.drawer tbody tr:nth-child(2) input[min="0"]', '1');
    await click('保存草稿');
    await wait(() => document.querySelectorAll('.drawer .status-link.success').length === 2, '双渠道草稿');
    await click('发布已保存草稿');
    await toast('已发布新修订');
    await shown('tbody .status-link', '已发布');
    await click('.drawer-head button');

    stage = '密钥授权';
    await click('[aria-label=访问密钥]');
    await click('新建密钥');
    await fill('[placeholder=登录名或姓名]', 'alice');
    await click('搜索');
    await choose('.modal select', 'alice');
    await fill('.modal input[placeholder="例如：内部数据同步"]', 'live-test');
    await shown('.alias-option', 'live-demo');
    await click('.alias-option input');
    await click('创建密钥');
    const key = (await el('code.secret')).textContent.trim();
    check(key.length > 16, '密钥签发');
    await click('已保存，关闭');
    const models = token => fetch('/v1/models', {
      headers: { Authorization: 'Bearer ' + token }, cache: 'no-store'
    });
    await wait(async () => {
      const res = await models(key);
      if (!res.ok) return false;
      const data = (await res.json()).data;
      return data.length === 1 && data[0].id === 'live-demo';
    }, '模型授权快照');
    stage = '密钥轮换';
    await click('[aria-label=轮换]');
    const rotated = (await el('code.secret')).textContent.trim();
    check(rotated !== key && rotated.length > 16, '轮换未生成新密钥');
    await click('已保存，关闭');
    await wait(async () => (await models(key)).status === 401, '旧密钥仍有效');
    check((await models(rotated)).ok, '新密钥无效');

    stage = '上游调用';
    const complete = (model, content = 'plain', stream = false) => fetch('/v1/chat/completions', {
      method: 'POST', headers: { Authorization: 'Bearer ' + rotated, 'Content-Type': 'application/json' },
      body: JSON.stringify({ model, stream, messages: [{ role: 'user', content }] })
    });
    check((await complete('mock-1')).status === 403, '不应允许绕过别名授权');
    const chat = await complete('live-demo');
    const id = chat.headers.get('x-request-id');
    check(chat.ok && id && (await chat.json()).choices[0].message.content === 'ok', '真实转发 ' + chat.status);

    stage = '账单核对';
    await click('[aria-label=账单对账]');
    await el('.reconcile-form');
    check(find('tbody td').textContent === id, '请求关联');
    await fill('.reconcile-form input[pattern]', 'CNY');
    await fill('.reconcile-form input[inputmode=decimal]', '0.12345678');
    await fill('.reconcile-form input[maxlength="100"]', 'local-' + id);
    await click('确认并修复预算');
    await shown('tbody .status-link', '已核对');
    await shown('tbody', 'local-' + id);
    await click('费用明细');
    await shown('tbody', '0.12345678 CNY');
    const details = await (await fetch('/api/admin/requests/' + id + '/costs')).json();
    check(details.some(c => c.kind === 'purchase' && c.status === 'NO_POLICY'
      && c.confirmed_amount === '0.12345678'), '原账单与确认金额');

    stage = '分时价格';
    await click('[aria-label=价格策略]');
    await click('新建策略');
    await fill('.modal input', 'Live rates');
    await click('创建');
    await toast('策略已创建');
    await click('添加时段');
    await wait(() => document.querySelectorAll('.period-row').length === 2, '第二个时段');
    const periods = document.querySelectorAll('.period-row');
    for (const [i, row] of periods.entries()) {
      const [start, end] = row.querySelectorAll('input[type=number]');
      const [input, output, cached] = row.querySelectorAll('input[inputmode=decimal]');
      enter(start, i ? '720' : '0');
      enter(end, i ? '1440' : '720');
      enter(input, '10');
      enter(output, '30');
      enter(cached, i ? '4.00005' : '2.00005');
    }
    await click('发布新版本');
    await shown('.version', '00:00–12:00');
    await shown('.version', '12:00–24:00');
    await choose('.drawer .form-grid select:not(:disabled)', 'mock-1');
    await shown('.bind-row', 'mock-1');
    await choose('.drawer .form-grid select:not(:disabled)', 'mock-2');
    await shown('.bind-row', 'mock-2');
    await choose('.drawer .form-grid select:not(:disabled)', 'live-demo');
    await shown('.bind-row', '参考');
    await click('.drawer-head button');

    stage = '硬预算及限流配置';
    await click('[aria-label=访问密钥]');
    await click('[aria-label=限流与月度预算]');
    await fill('.limits input[inputmode=decimal]', '0.02100000');
    await choose('.limits select', '硬预算');
    await click('保存预算');
    await shown('.budget-row', '硬预算');
    await shown('.budget-row', '上限 0.021');
    const idle = () => wait(() => !button('刷新余额').disabled, '等待余额更新');
    async function limits(rpm, tpm, concurrency) {
      await idle();
      const fields = [...document.querySelectorAll('.limits input[type=number]')];
      const expected = [rpm, tpm, concurrency].map(String);
      fields.forEach((field, i) => enter(field, expected[i]));
      await click('保存限流');
      await idle();
      check(!find('.limits .inline-error') && fields.every((field, i) => field.value === expected[i]), '限流保存失败');
    }
    async function rejected(code) {
      const response = await complete('live-demo');
      check(response.status === 429 && (await response.json()).error.code === code, '应拒绝 ' + code);
    }
    async function refresh() {
      await click('刷新余额');
      await idle();
      check(!find('.limits .inline-error'), '余额读取失败');
      return find('.budget-row').textContent;
    }
    await limits(0, 1499, 0);
    await rejected('tpm');
    await limits(0, 0, 1);

    stage = '在途预留和并发拒绝';
    const pending = complete('live-demo', 'race');
    await wait(async () => {
      const row = await refresh();
      return row.includes('预留 0.021') && row.includes('已用 0.00') && row.includes('已达上限');
    }, '预留必须占满硬预算');
    await rejected('concurrency');
    await limits(0, 0, 0);
    await rejected('budget_exhausted');
    window.releaseUpstream('ready');
    const priced = await pending;
    const requestId = priced.headers.get('x-request-id');
    check(priced.ok && requestId && (await priced.json()).choices[0].message.content === 'ok', '已计价请求失败');

    stage = '采购与参考账单';
    async function verifyCosts(request) {
      const costs = await (await fetch('/api/admin/requests/' + request + '/costs')).json();
      const purchase = costs.find(c => c.kind === 'purchase');
      const reference = costs.find(c => c.kind === 'reference');
      check(costs.length === 2 && purchase && reference, '缺少采购或参考账单');
      const hour = (new Date(purchase.started_at).getUTCHours() + 8) % 24;
      check(Number.isInteger(hour), '账单开始时间');
      // 普通输入 1000、缓存读取 200、输出 300。预留按 1200 个普通输入计算。
      const expected = hour < 12 ? '0.01940001' : '0.01980001';
      for (const cost of costs) {
        check(cost.status === 'PRICED' && cost.currency === 'CNY' && cost.amount === expected
          && cost.items.cache_read === (hour < 12 ? '0.00040001' : '0.00080001')
          && cost.price.start_min === (hour < 12 ? 0 : 720), '时段和金额不一致');
      }
      return expected;
    }
    const display = await verifyCosts(requestId);
    const balance = await refresh();
    check(balance.includes('已用 ' + display) && balance.includes('预留 0.00')
      && !balance.includes('已达上限'), '预算应只扣采购价并释放预留');

    stage = 'RPM 和剩余额度';
    await limits(1, 0, 0);
    await rejected('rpm');
    await limits(0, 0, 0);
    await rejected('budget_exhausted');
    check(await refresh() === balance, '拒绝请求改变了预算');

    stage = '软预算超限';
    await choose('.limits select', '软预算');
    await click('保存预算');
    await shown('.budget-row', '软预算');
    const soft = await complete('live-demo');
    const softId = soft.headers.get('x-request-id');
    check(soft.ok && softId && softId !== requestId, '软预算应允许超限');
    const softAmount = await verifyCosts(softId);
    const units = value => BigInt(value.replace('.', ''));
    const spent = (units(display) + units(softAmount)).toString().padStart(8, '0');
    const over = await refresh();
    check(over.includes('已用 0.' + spent) && over.includes('预留 0.00')
      && over.includes('已达上限'), '软预算超限余额不一致');

    stage = '账单页面金额';
    await click('[aria-label=账单对账]');
    await click('费用明细');
    await wait(() => {
      return [[requestId, display], [softId, softAmount]].every(([billId, amount]) => {
        const rows = [...document.querySelectorAll('tbody tr')].filter(r => r.cells[0].textContent === billId);
        return rows.length === 2 && rows.every(r => r.cells[3].textContent === amount + ' CNY');
      });
    }, '账单页面与结算不一致');

    stage = '运营报表与冲正';
    await operations({ jobs, check, wait, find, el, shown, click, fill, choose, complete, spent: BigInt(spent) });

    stage = '撤销与退出';
    await click('[aria-label=访问密钥]');
    await click('[aria-label=撤销]');
    await shown('tbody', '已撤销');
    await wait(async () => (await models(rotated)).status === 401, '撤销后仍可调用');
    await click('.account-trigger');
    await click('[role=menuitem]');
    await el('.login-form');
    check((await session()).status === 401, '登出后会话仍有效');
    return 'passed';
  } catch (e) {
    return stage + ': ' + (e.constructor === Error ? e.message : e.name);
  }
}

async function run() {
  await send('Browser.setDownloadBehavior', { behavior: 'deny' });
  const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
  const page = (method, params) => send(method, params, sessionId);
  await page('Page.enable');
  await page('Network.enable');
  await page('Runtime.enable');
  await page('Runtime.addBinding', { name: 'releaseUpstream' });
  await page('Runtime.addBinding', { name: 'advanceJobs' });
  const url = new URL('/admin#/channels', api).href;
  await page('Page.navigate', { url });
  for (let i = 0; i < 100; i++) {
    const ready = await page('Runtime.evaluate', { expression: 'document.readyState === "complete" && location.href === ' + JSON.stringify(url) });
    if (ready.result.value) break;
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  const { result } = await page('Runtime.evaluate', {
    expression: '(' + exercise.toString() + ')(' + JSON.stringify(upstream) + ',' + verifyOperations.toString() + ',' + verifyJobs.toString() + ')',
    awaitPromise: true, returnByValue: true
  });
  if (result.value !== 'passed') throw new Error(result.value || '页面脚本异常');
  if (failedStatus) throw new Error('管理接口异常 ' + failedStatus);
  console.log('Live admin lifecycle passed');
}

let timer;
try {
  await Promise.race([run(), new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error('Chrome timeout')), 60000);
    child.once('error', () => reject(new Error('Chrome launch failed')));
    child.once('exit', () => reject(new Error('Chrome exited')));
  })]);
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
} finally {
  clearTimeout(timer);
  if (child.pid && child.exitCode === null && !child.signalCode) {
    const closed = once(child, 'exit');
    child.kill();
    await closed;
  }
  await rm(profile, { recursive: true, force: true, maxRetries: 3 });
}
