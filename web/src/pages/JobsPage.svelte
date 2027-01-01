<script>
  import { onMount } from 'svelte';
  import { RefreshCw, Inbox } from '@lucide/svelte';
  import { get, money, tokens, percent, dateTime } from '../api.js';
  import { notify } from '../toast.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import Pager from '../components/Pager.svelte';

  // 运营日报与后台任务：日报按租户与日期唯一，任务列表不暴露租约令牌与密钥。
  const states = { queued: '等待执行', running: '执行中', done: '已完成', failed: '失败' };

  let { channels = [] } = $props();

  let reports = $state([]);
  let jobs = $state([]);
  let state = $state('failed');
  let busy = $state(false);
  let tab = $state('reports');

  const PAGE_SIZE = 10;
  let reportPage = $state(1);
  let jobPage = $state(1);
  let reportCounted = $state(false);
  let jobCounted = $state(false);
  let pagedReports = $derived(reports.slice((reportPage - 1) * PAGE_SIZE, reportPage * PAGE_SIZE));
  let pagedJobs = $derived(jobs.slice((jobPage - 1) * PAGE_SIZE, jobPage * PAGE_SIZE));

  async function refresh(filter = state) {
    if (busy) return;
    busy = true;
    try {
      const [daily, list] = await Promise.all([
        get('daily-reports'),
        get('jobs' + (filter ? '?state=' + filter : ''))
      ]);
      reports = daily;
      jobs = list;
      state = filter;
      reportPage = 1;
      jobPage = 1;
    } catch (e) {
      notify(e.message, 'error');
    } finally {
      busy = false;
    }
  }

  function jobLabel(job) {
    if (job.kind === 'repair') return '未结尝试与账单修复';
    if (job.kind === 'daily') return '日报 · ' + job.report_day;
    return '探测 · ' + (channels.find((c) => c.id === job.channel_id)?.name ?? job.channel_id);
  }

  onMount(() => { void refresh(); });
</script>

<div class="page-fill">
  <PageToolbar title="运营日报">
    {#snippet right()}
      <button class="ghost" onclick={() => refresh()} disabled={busy}><RefreshCw size={15} /> 刷新</button>
    {/snippet}
    {#snippet filters()}
      <div class="tabs">
        <button class={{ 'active': tab === 'reports' }} onclick={() => (tab = 'reports')}>日报</button>
        <button class={{ 'active': tab === 'jobs' }} onclick={() => (tab = 'jobs')}>后台任务</button>
      </div>
      {#if tab === 'jobs'}
        <select aria-label="任务状态" value={state} disabled={busy} onchange={(e) => refresh(e.currentTarget.value)}>
          <option value="">所有状态</option>
          {#each Object.entries(states) as [key, name]}<option value={key}>{name}</option>{/each}
        </select>
      {/if}
    {/snippet}
  </PageToolbar>

  <div class="panel">
    <div class={['table-scroll', { 'table-busy': busy }]}>
      {#if tab === 'reports'}
        <table class="data-table">
          <thead>
            <tr><th>日期</th><th>请求 / 尝试</th><th>成功率</th><th>首字 P95</th><th>Token</th><th>已确认 / 待核对</th><th>生成时间</th></tr>
          </thead>
          <tbody>
            {#each pagedReports as { summary: s, report_day, job_state, generated_at } (report_day)}
              <tr>
                <td class="strong-cell">
                  {report_day}
                  {#if job_state !== 'done'}<span class="cell-sub">重算状态：{states[job_state]}，显示上次结果</span>{/if}
                </td>
                <td>{s.request_count} / {s.attempt_count}</td>
                <td>{percent(s.success_rate)}</td>
                <td>{s.first_content_p95_ms == null ? '—' : s.first_content_p95_ms + ' ms'}</td>
                <td>{tokens(s.total_tokens)}</td>
                <td class="wrap-cell">
                  {#each s.costs as c}
                    <div>{c.currency ?? '未知币种'} {money(c.confirmed_amount)} / {money(c.pending_amount)} · 待核对 {c.pending_count} 笔 · 未知 {c.unknown_count} 笔 · 已冲正 {c.corrected_count} 笔</div>
                  {:else}—{/each}
                </td>
                <td>{dateTime(generated_at)}</td>
              </tr>
            {:else}
              <tr class="empty-row"><td colspan="7"><div class="table-empty"><Inbox size={26} /><span>{busy ? '读取中…' : '暂无日报'}</span></div></td></tr>
            {/each}
          </tbody>
        </table>
        <Pager page={reportPage} pageSize={PAGE_SIZE} total={reportCounted ? reports.length : null}
          hasMore={reportPage * PAGE_SIZE < reports.length} onChange={(p) => { reportCounted = true; reportPage = p; }} />
      {:else}
        <table class="data-table">
          <thead>
            <tr><th>任务</th><th>状态</th><th>尝试次数</th><th>计划时间</th><th>租约到期</th><th>结束时间</th><th>最近错误</th></tr>
          </thead>
          <tbody>
            {#each pagedJobs as job (job.job_key)}
              <tr>
                <td>{jobLabel(job)}</td>
                <td>
                  <span class={['status-link', { 'success': job.state === 'done', 'danger': job.state === 'failed' }]}>
                    {states[job.state] ?? job.state}
                  </span>
                </td>
                <td>{job.attempts}</td>
                <td>{dateTime(job.run_at)}</td>
                <td>{dateTime(job.lease_until)}</td>
                <td>{dateTime(job.finished_at)}</td>
                <td class="wrap-cell">{job.last_error ?? '—'}</td>
              </tr>
            {:else}
              <tr class="empty-row"><td colspan="7"><div class="table-empty"><Inbox size={26} /><span>{busy ? '读取中…' : '没有符合条件的任务'}</span></div></td></tr>
            {/each}
          </tbody>
        </table>
        <Pager page={jobPage} pageSize={PAGE_SIZE} total={jobCounted ? jobs.length : null}
          hasMore={jobPage * PAGE_SIZE < jobs.length} onChange={(p) => { jobCounted = true; jobPage = p; }} />
      {/if}
    </div>
  </div>
</div>

<style>
  .strong-cell { font-weight: 650; color: var(--text); }
  .wrap-cell { white-space: normal; }
</style>
