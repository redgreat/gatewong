// 在入口模块执行前装载模拟接口，使用生产包实际渲染的表单和按钮。
(() => {
  const channels = Array.from({ length: 30 }, (_, i) => ({ id: i + 1, name: '渠道' + i, status: 'active' }));
  const models = channels.map(c => ({ channel_id: c.id, id: c.id, upstream_model: 'model-' + c.id }));
  const bills = Array.from({ length: 205 }, (_, i) => ({
    request_id: i + 1, seq: 1, channel_model_id: 30, currency: 'CNY', kind: 'purchase',
    original_amount: '1234567890.00000001', amount: '0.00000001',
    confirmed_amount: i === 204 ? '1.20000000' : null
  }));
  let loggedIn = false;
  let attempts = 0;
  let batches = 0;
  let sessionReads = 0;
  let lastQuery;
  const errors = [];
  window.addEventListener('error', e => errors.push(e.message));
  window.addEventListener('unhandledrejection', e => errors.push(String(e.reason)));
  const reply = (data, status = 200) => Response.json(data, { status });
  window.fetch = async (input, options = {}) => {
    const url = new URL(input, location.href);
    const path = url.pathname.replace(/^\/api\/admin\//, '');
    switch (path) {
      case '/ready': return reply({});
      case 'session':
        sessionReads++;
        return loggedIn ? reply({ username: '管理员', role: 'admin', csrf_token: 'test-token' }) : reply({}, 401);
      case 'login': {
        const body = JSON.parse(options.body);
        loggedIn = options.method === 'POST' && body.loginname === 'demo' && body.password === 'test';
        return loggedIn ? reply({}) : reply({}, 401);
      }
      case 'logout':
        if (options.method !== 'POST' || options.headers['X-CSRF-Token'] !== 'test-token') return reply({}, 403);
        if (++attempts === 1) return reply({ error: 'unavailable' }, 503);
        loggedIn = false;
        return reply({ status: 'signed_out' });
      case 'overview': return reply({
        request_count: 15, attempt_count: 16, pending_count: 1,
        first_content_samples: 0, first_content_p95_ms: null
      });
      case 'trend': return reply({ items: [
        { bucket: '08:00', request_count: 5, success_count: 5 },
        { bucket: '09:00', request_count: 10, success_count: 9 }
      ] });
      case 'providers':
      case 'aliases': return reply([]);
      case 'channels': return reply(channels);
      case 'channel-models': batches++; return reply(models);
      case 'costs/details':
      case 'reconciliation': {
        const q = lastQuery = Object.fromEntries(url.searchParams);
        const rows = bills.filter(b => (!q.request_id || String(b.request_id) === q.request_id)
          && (!q.state || q.state === (b.confirmed_amount === null ? 'pending' : 'confirmed')));
        const offset = (q.page - 1) * q.page_size;
        return reply({ total: rows.length, items: rows.slice(offset, offset + Number(q.page_size)) });
      }
      default: errors.push('意外请求 ' + path); return reply({}, 404);
    }
  };

  const find = selector => document.querySelector(selector);
  const check = (ok, msg) => { if (!ok) throw new Error(msg); };
  const settle = () => new Promise(resolve => setTimeout(resolve, 10));
  async function click(selector) {
    const button = find(selector);
    check(button && !button.disabled, '按钮不可用 ' + selector);
    button.click();
    await settle();
  }
  function fill(selector, value) {
    const el = find(selector);
    el.value = value;
    el.dispatchEvent(new Event(el.tagName === 'SELECT' ? 'change' : 'input', { bubbles: true }));
  }
  async function login(password) {
    fill('[autocomplete=username]', 'demo');
    fill('[type=password]', password);
    await settle();
    await click('.login-btn');
  }
  async function logout() {
    await click('.account-trigger');
    await click('[role=menuitem]');
  }

  async function verify() {
    await settle();
    await login('bad');
    check(find('.login-error') && !find('[type=password]').value, '登录失败应清空密码');
    await login('test');
    check(sessionReads === 2 && loggedIn && find('.account-trigger'), '登录后未重新验证会话');
    check(batches === 1 && find('tbody').textContent.includes('model-30'), '未使用批量模型');
    check(find('tbody').textContent.includes('1,234,567,890.00000001 CNY'), '金额丢失精度');
    check(find('.pager').textContent.includes('205 条'), '未显示服务端总数');
    for (let n = 1; n <= 20; n++) await click('[aria-label=下一页]');
    check(find('tbody td').textContent === '201' && find('[aria-label=下一页]').disabled, '末页边界错误');
    fill('.query-bar input', ' 205 ');
    fill('.query-bar select', 'confirmed');
    await click('.query-actions button:last-child');
    check(lastQuery.page === '1' && lastQuery.request_id === '205' && lastQuery.state === 'confirmed'
      && find('tbody td').textContent === '205', '筛选参数或页码错误');
    fill('.query-bar select', 'pending');
    await click('.query-actions button:last-child');
    check(find('.pager').textContent.includes('0 条'), '状态筛选空页错误');
    await click('.query-actions button:first-child');
    check(find('.pager').textContent.includes('205 条'), '重置错误');
    await click('.tabs button:last-child');
    check(find('tbody').textContent.includes('0.00000001 CNY'), '费用明细金额错误');
    await click('[aria-label=渠道管理]');
    check(batches === 2 && find('tbody').textContent.includes('渠道0'), '渠道页批量请求次数错误');
    await click('[aria-label=模型与路由]');
    check(batches === 3, '路由页批量请求次数错误');
    await click('[aria-label=概览]');
    check(find('.range-summary').textContent.includes('首字 P95 —'), '无样本时不能显示零延迟');
    const chart = find('[role=slider]');
    chart.focus();
    for (const [key, value] of [['ArrowRight', '2'], ['Home', '1'], ['End', '2']]) {
      chart.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true }));
      await settle();
      check(chart.getAttribute('aria-valuenow') === value, '趋势图键盘选择错误 ' + key);
    }
    check(chart.getAttribute('aria-valuetext').includes('90.0%'), '趋势图未朗读当前时间桶的成功率');
    await logout();
    check(loggedIn && find('.account-trigger') && find('.toast-item.error'), '退出失败未保留会话或提示');
    await logout();
    check(!loggedIn && find('.login-form'), '重试退出未返回登录页');
    check(!errors.length, errors.join(', '));
  }

  document.addEventListener('DOMContentLoaded', async () => {
    const result = document.createElement('output');
    result.id = 'test-result';
    try {
      await verify();
      result.textContent = 'passed';
    } catch (error) {
      result.textContent = [error.message, ...errors].join(' / ');
    }
    document.body.append(result);
  });
})();
