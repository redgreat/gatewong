// 随 live.mjs 注入浏览器，在同一管理员会话和同一访问密钥下核对运营数据。
export async function verifyOperations({ jobs, check, wait, find, el, shown, click, fill, choose, complete, spent }) {
  const rows = () => [...document.querySelectorAll('.panel tbody tr')];
  const cell = (row, n) => row.cells[n].textContent.trim();
  const rowFor = label => rows().find(row => cell(row, 0) === label);
  const idle = () => el('.query-actions button:last-child:not(:disabled)');
  const query = async () => {
    await click('.query-actions button:last-child');
    await idle();
  };
  async function report(path) {
    const response = await fetch('/api/admin/' + path, { cache: 'no-store' });
    check(response.ok, '报表读取失败 ' + response.status);
    return response.json();
  }
  async function stream(content, marker) {
    const response = await complete('live-demo', content, true);
    const id = response.headers.get('x-request-id');
    const body = await response.text();
    check(response.ok && id && body.includes('你') && body.includes(marker), '流式调用 ' + content);
    check(body.includes('[DONE]') === (marker === '[DONE]'), '断流结束标记');
    return id;
  }

  const day = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Asia/Shanghai' });
  let from = day.format(new Date((await report('requests?page_size=10')).items.at(-1).started_at));
  const broken = await stream('partial', 'stream_interrupted');
  const switched = await stream('switch-stream', '[DONE]');
  const detail = await report('requests/' + switched);
  const interrupted = await report('requests/' + broken);
  const [primary, backup] = detail.attempts;
  check(detail.status === 'completed' && detail.attempts.length === 2
    && primary.failure_reason === 'http_429' && primary.pending_amount === '0.00005000'
    && backup.channel_name === 'Backup channel' && backup.confirmed_amount === '0.00014000',
    '换线费用或顺序错误');
  check(interrupted.status === 'interrupted' && interrupted.attempts.length === 1
    && interrupted.attempts[0].pending_amount === '0.00014000', '首帧后断流不得换线');

  // 两个有内容的流式请求按连续百分位插值。普通响应及 429 没有首帧样本。
  const times = [interrupted.attempts[0].first_content_ms, backup.first_content_ms].sort((a, b) => a - b);
  check(times.every(Number.isInteger) && primary.first_content_ms === null, '首字样本缺失');
  const p95 = (times[0] * 5 + times[1] * 95) / 100;

  // 整数单位为 10^-8 CNY。前一笔无费率人工核对款未占用预算。
  const fixed = n => '0.' + String(n).padStart(8, '0');
  const confirmed = spent + 12345678n + 14000n;
  const adjustments = 17001n + 2002n;
  async function dashboard(corrected) {
    const pending = corrected ? 0 : 2;
    const today = day.format(new Date());
    const summary = await report('overview?date=' + from + '&to=' + today);
    check(summary.request_count === 5 && summary.attempt_count === 6 && summary.total_tokens === 4519
      && summary.success_count === 4 && summary.pending_count === pending
      && summary.first_content_samples === 2 && summary.first_content_p95_ms === p95, '概览请求、尝试、用量或 P95');
    const [cost] = summary.costs;
    check(summary.costs.length === 1 && cost.currency === 'CNY'
      && cost.confirmed_amount === fixed(confirmed + (corrected ? adjustments : 0n))
      && cost.pending_amount === (corrected ? null : '0.00019000')
      && cost.corrected_count === (corrected ? 3 : 1), '概览采购金额或冲正次数');
    await click('[aria-label=概览]');
    if (from !== today) await click('近 7 天');
    await shown('.range-summary', '请求 5 · 尝试 6 · 待核对 ' + pending + ' · 首字 P95 ' + p95 + ' ms（2 个样本）');
    const chart = await el('.trend [role=slider]');
    chart.focus();
    chart.dispatchEvent(new KeyboardEvent('keydown', { key: 'End', bubbles: true }));
    // 跨日时切换到近七天的日桶，其他情况按小时验证最后一个桶。
    const bucket = date => from === today ? Math.floor(Date.parse(date) / 3600000) : day.format(new Date(date));
    const lastP95 = bucket(detail.started_at) === bucket(interrupted.started_at) ? p95 : backup.first_content_ms;
    await shown('.trend-tip', '首字 P95 ' + lastP95 + ' ms');
  }

  async function logs(corrected) {
    await click('[aria-label=调用日志]');
    await idle();
    const today = day.format(new Date());
    if (from !== today) {
      await fill('.query-fields label:first-child input', from);
      await fill('.query-fields label:nth-child(2) input', today);
      await query();
    }
    await shown('.pager', '共 2 条');
    const main = rowFor('Local channel');
    const other = rowFor('Backup channel');
    check(main && other && cell(main, 2) === '5 / 5' && cell(other, 2) === '1 / 1'
      && cell(other, 4) === '0.00014 CNY' && cell(main, 5) === (corrected ? '—' : '0.00019 CNY'),
      '渠道分组费用');
    await choose('[aria-label=费用分组]', '按模型别名');
    await shown('.pager', '共 1 条');
    const alias = rowFor('live-demo');
    check(alias && cell(alias, 2) === '5 / 6' && cell(alias, 3) === '4,519', '别名汇总请求与 Token');
    const display = fixed(confirmed + (corrected ? adjustments : 0n)).replace(/0+$/, '');
    check(cell(alias, 4) === display + ' CNY', '别名汇总已确认金额');
    check(cell(alias, 5) === (corrected ? '—' : '0.00019 CNY')
      && cell(alias, 7) === (corrected ? '3' : '1'), '别名待核对金额或冲正次数');
    await click('[aria-label=查看调用日志]');
    await shown('.pager', '共 5 条');
    const retry = rowFor(switched);
    const cut = rowFor(broken);
    check(retry && cut && cell(retry, 4) === '2' && cell(retry, 6) === '11'
      && cell(cut, 3) === '中断' && cell(cut, 4) === '1' && cell(cut, 6) === '8'
      && [retry, cut].every(r => cell(r, 7) === (corrected ? '0' : '1')), '调用日志尝试计数');
    check(cell(retry, 5) === String(backup.first_content_ms)
      && cell(cut, 5) === String(interrupted.attempts[0].first_content_ms), '日志首字延迟与尝试明细不符');
    await click(switched);
    await shown('.attempt', 'http_429');
    await shown('.attempt', '尝试 2 · Backup channel / mock-2');
    await shown('.attempt', corrected ? 'CORRECTED · 采购 0.00002002 CNY' : 'PENDING_REVIEW · 采购 0.00005 CNY');
    await click('.drawer-head button');
    await choose('[aria-label=请求状态]', '中断');
    await query();
    check(rows().length === 1 && rowFor(broken), '中断状态过滤');
    await choose('[aria-label=请求状态]', '全部');
    await fill('[placeholder=精确查询]', broken);
    await query();
    check(rows().length === 1 && rowFor(broken), '请求 ID 过滤');
    await click(broken);
    await shown('.attempt', corrected ? 'CORRECTED · 采购 0.00017001 CNY' : 'PENDING_REVIEW · 采购 0.00014 CNY');
    await shown('.attempt summary', '原始采购 · 0.00014 CNY');
    await click('.drawer-head button');
  }

  async function budget(expected) {
    await click('[aria-label=访问密钥]');
    await click('[aria-label=限流与月度预算]');
    await shown('.budget-row', '已用 ' + fixed(expected));
    await shown('.budget-row', '预留 0.00');
  }

  // 断流和 429 均带用量，先按暂计价入预算，冲正时只调整差额。
  await budget(spent + 14000n + 19000n);
  await dashboard(false);
  await logs(false);
  const daily = await jobs({ check, wait, find, el, shown, click, choose, report, rows, cell, p95 });
  from = daily.day;
  await click('[aria-label=账单对账]');
  for (const [id, amount] of [[broken, '0.00017001'], [switched, '0.00002002']]) {
    await idle();
    await fill('[placeholder=精确筛选]', id);
    await query();
    check(cell(rows()[0], 0) === id && cell(rows()[0], 1) === '1', '冲正尝试定位错误');
    await fill('.reconcile-form input[inputmode=decimal]', amount);
    await fill('.reconcile-form input[maxlength="100"]', 'ops-' + id);
    await click('确认并修复预算');
    await shown('tbody', 'ops-' + id);
  }
  await daily.recompute();
  await dashboard(true);
  await logs(true);
  await budget(spent + 14000n + adjustments);
}
