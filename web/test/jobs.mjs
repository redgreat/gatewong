// 只通过测试管道协调模拟上游和调度器。所有页面和读接口仍访问真实网关。
export async function verifyJobs({ check, wait, find, el, shown, click, choose, report, rows, cell, p95 }) {
  const list = () => report('jobs');
  const daily = () => report('daily-reports');
  const idle = () => el('.table-scroll:not(.table-busy)');
  const money = amount => amount == null ? '—' : amount.replace(/0+$/, '');
  const jobRow = label => rows().find(row => cell(row, 0) === label);
  const channel = 'Local channel';
  const label = '探测 · ' + channel;
  const channels = await report('channels');
  const primary = channels.find(c => c.name === channel).id;
  const alias = (await report('aliases')).find(a => a.name === 'live-demo').id;

  async function probe(step, attempts, state) {
    window.advanceJobs(step);
    const job = await wait(async () => (await list()).find(j => j.channel_id === primary
      && j.attempts === attempts && j.state === state), '定时探测 ' + step);
    check(job.last_error === (state === 'done' ? null : 'http_503')
      && !('lease_token' in job) && !('secret' in job), '任务错误码或敏感字段');
    return job.job_key;
  }

  async function showProbe(state, attempts, error) {
    await click('[aria-label=运营日报]');
    await idle();
    await click('后台任务');
    await choose('[aria-label=任务状态]', state);
    await idle();
    const row = jobRow(label);
    check(row && cell(row, 1) === state && cell(row, 2) === String(attempts)
      && cell(row, 4) === '—' && cell(row, 6) === error, '探测状态 ' + state + ' 第 ' + attempts + ' 次');
    check(rows().every(r => cell(r, 1) === state), '任务状态筛选');
  }

  async function channelStatus(failed) {
    await click('[aria-label=渠道管理]');
    await idle();
    const main = jobRow(channel);
    const backup = jobRow('Backup channel');
    check(main && backup && cell(main, 3) === '已启用' && cell(main, 4) === (failed ? 'http_503' : '—')
      && cell(backup, 4) === '—', '探测状态不应串线或停用渠道');
    await wait(async () => {
      const routes = await report('aliases/' + alias + '/simulate');
      const first = routes.find(r => r.channel_id === primary);
      return first && (failed ? first.excluded_reason === 'circuit_open' : first.eligible)
        && routes.some(r => r.channel_id !== primary && r.eligible);
    }, '探测冷却与可用线路');
  }

  async function checkReport(record, pending, corrected) {
    const overview = await report('overview?date=' + record.report_day);
    const summary = record.summary;
    const equal = (a, b) => Object.keys(a).length === Object.keys(b).length
      && Object.keys(a).every(k => typeof a[k] === 'object' && a[k] !== null
        ? b[k] != null && equal(a[k], b[k]) : a[k] === b[k]);
    check(equal(summary, overview), '日报与同日运营概览不一致');
    const [cost] = summary.costs;
    const grouped = await report('costs/summary?group_by=date&date=' + record.report_day);
    check(grouped.total === 1 && grouped.items[0].group_id === record.report_day
      && Object.keys(cost).every(k => grouped.items[0][k] === cost[k]), '日报与按日费用不一致');
    check(summary.request_count === 5 && summary.attempt_count === 6 && summary.first_content_p95_ms === p95
      && cost.pending_count === pending && cost.corrected_count === corrected, '日报汇总口径');
    await click('[aria-label=运营日报]');
    await idle();
    const [row] = rows();
    check(rows().length === 1 && cell(row, 0) === record.report_day && cell(row, 1) === '5 / 6'
      && cell(row, 2) === '80.00%' && cell(row, 3) === p95 + ' ms' && cell(row, 4) === '4,519'
      && cell(row, 5).includes('CNY ' + money(cost.confirmed_amount) + ' / ' + money(cost.pending_amount))
      && cell(row, 5).includes('待核对 ' + pending + ' 笔') && cell(row, 5).includes('已冲正 ' + corrected + ' 笔'),
      '日报页面与接口不一致');
  }

  const key = await probe('schedule', 1, 'queued');
  await showProbe('等待执行', 1, 'http_503');
  await channelStatus(true);
  check(await probe('retry', 2, 'queued') === key, '第二次探测更换了任务');
  await showProbe('等待执行', 2, 'http_503');
  check(await probe('exhaust', 3, 'failed') === key, '重试耗尽前任务不应更换');
  await showProbe('失败', 3, 'http_503');
  const [initial] = await daily();
  check(initial?.job_state === 'done', '日报首次生成');
  check(await probe('recover', 1, 'done') !== key, '下一轮探测应使用新任务');
  await showProbe('已完成', 1, '—');
  await channelStatus(false);
  const repeated = await daily();
  check(repeated.length === 1 && repeated[0].generated_at === initial.generated_at
    && JSON.stringify(repeated[0].summary) === JSON.stringify(initial.summary), '相同日报重复生成');
  await checkReport(initial, 2, 1);

  return {
    day: initial.report_day,
    async recompute() {
      const [stale] = await daily();
      check(stale.job_state === 'queued' && stale.generated_at === initial.generated_at
        && stale.summary.pending_count === 2, '冲正后应重排原业务日并保留旧日报');
      await click('[aria-label=运营日报]');
      await shown('.cell-sub', '等待执行，显示上次结果');
      await click('后台任务');
      await choose('[aria-label=任务状态]', '等待执行');
      await idle();
      const queued = jobRow('日报 · ' + initial.report_day);
      check(queued && cell(queued, 2) === '0', '日报重算应重置尝试次数');
      window.advanceJobs('recompute');
      const updated = await wait(async () => {
        const reports = await daily();
        return reports.length === 1 && reports[0].job_state === 'done' && reports[0];
      }, '等待日报重算');
      check(updated.generated_at !== initial.generated_at && updated.report_day === initial.report_day,
        '冲正后日报未更新或生成了其他日期');
      await click('日报');
      await click('刷新');
      await idle();
      check(!find('.cell-sub'), '刷新后仍显示过期日报');
      await checkReport(updated, 0, 3);
    }
  };
}
