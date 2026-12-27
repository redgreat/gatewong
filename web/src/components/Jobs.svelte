<script>
  let { api, channels } = $props();
  const states = { queued:'等待执行', running:'执行中', done:'已完成', failed:'失败' };
  let reports = $state([]);
  let jobs = $state([]);
  let state = $state('failed');
  let busy = $state(false);
  let error = $state('');

  function time(value) {
    return value ? new Date(value).toLocaleString('zh-CN', {timeZone:'Asia/Shanghai'}) : '—';
  }

  async function refresh(filter = state) {
    if (busy) return;
    busy = true;
    error = '';
    try {
      const daily = await api('daily-reports');
      const list = await api('jobs' + (filter ? '?state=' + filter : ''));
      reports = daily;
      jobs = list;
      state = filter;
    } catch (e) {
      error = e.message;
    } finally {
      busy = false;
    }
  }
</script>

<details ontoggle={event => { if (event.currentTarget.open) void refresh(); }}>
  <summary>运营日报与后台任务</summary>
  <div class="bar">
    <span>上海时间 · 最近 31 份日报</span>
    <button disabled={busy} onclick={() => refresh()}>刷新</button>
  </div>
  {#if error}<p role="alert">{error}</p>{/if}
  <div class="scroll" aria-busy={busy}>
    <table>
      <thead><tr><th>日期</th><th>请求 / 尝试</th><th>成功率</th><th>首字 P95</th><th>Token</th><th>已确认 / 待核对金额</th><th>生成时间</th></tr></thead>
      <tbody>
        {#each reports as {summary: s, report_day, job_state, generated_at}}
          <tr>
            <td>{report_day}
              {#if job_state !== 'done'}<strong>更新{states[job_state]}，显示上次结果</strong>{/if}
            </td>
            <td>{s.request_count} / {s.attempt_count}</td>
            <td>{s.success_rate == null ? '—' : s.success_rate + '%'}</td>
            <td>{s.first_content_p95_ms == null ? '—' : s.first_content_p95_ms + ' ms'}</td>
            <td>{s.total_tokens ?? '—'}</td>
            <td>
              {#each s.costs as c}
                <div>{c.currency ?? '未知币种'} {c.confirmed_amount ?? '—'} / {c.pending_amount ?? '—'} · 未知 {c.unknown_count} 笔</div>
              {:else}—{/each}
            </td>
            <td>{time(generated_at)}</td>
          </tr>
        {:else}
          <tr><td colspan="7">{busy ? '读取中…' : '暂无日报'}</td></tr>
        {/each}
      </tbody>
    </table>
  </div>
  <div class="bar">
    <b>任务记录</b>
    <select aria-label="任务状态" value={state} disabled={busy} onchange={e => refresh(e.currentTarget.value)}>
      <option value="">所有状态</option>
      {#each Object.entries(states) as [key, name]}<option value={key}>{name}</option>{/each}
    </select>
    <span>最近 100 条</span>
  </div>
  <div class="scroll">
    <table>
      <thead><tr><th>任务</th><th>状态</th><th>尝试次数</th><th>计划时间</th><th>租约到期</th><th>结束时间</th><th>最近错误</th></tr></thead>
      <tbody>
        {#each jobs as job}
          <tr>
            <td>{job.kind === 'repair' ? '未结尝试与账单修复' : job.kind === 'daily' ? '日报 · ' + job.report_day : '探测 · ' + (channels.find(c => c.id === job.channel_id)?.name ?? job.channel_id)}</td>
            <td>{states[job.state]}</td><td>{job.attempts}</td>
            <td>{time(job.run_at)}</td><td>{time(job.lease_until)}</td><td>{time(job.finished_at)}</td>
            <td>{job.last_error ?? '—'}</td>
          </tr>
        {:else}
          <tr><td colspan="7">{busy ? '读取中…' : '没有符合条件的任务'}</td></tr>
        {/each}
      </tbody>
    </table>
  </div>
</details>

<style>
  details {max-width:1060px;background:white;border:1px solid #e2e8f0;border-radius:12px;padding:18px}
  summary {cursor:pointer;font-weight:650}
  .bar {display:flex;align-items:center;gap:12px;flex-wrap:wrap;margin:18px 0 8px}
  .scroll {overflow:auto}
  table {width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}
  td,th {white-space:nowrap;text-align:left;padding:10px;border-bottom:1px solid #e2e8f0}
  th {background:#f5f7fb}
  span {color:#475569}
  strong {display:block;color:#92400e}
  select,button {padding:6px;border-radius:6px;font:inherit;border:1px solid #cbd5e1}
  button {color:#1d4ed8;background:#eff6ff;cursor:pointer}
  [role=alert] {color:#991b1b}
</style>
