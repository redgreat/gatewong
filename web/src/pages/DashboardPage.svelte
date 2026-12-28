<script>
  import { onMount } from 'svelte';
  import { get } from '../api.js';
  import { money, tokens, percent } from '../api.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import QueryBar from '../components/QueryBar.svelte';
  import TrendChart from '../components/TrendChart.svelte';
  import EmptyState from '../components/EmptyState.svelte';

  // 概览：按小时或按日查看请求量趋势，并汇总成功率、首字延迟、Token 与费用。
  const today = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Asia/Shanghai' }).format(new Date());
  const ranges = [
    { label: '今天', hours: 0 },
    { label: '近 6 小时', hours: 6 },
    { label: '近 24 小时', hours: 24 },
    { label: '近 7 天', hours: 168 }
  ];
  const states = { completed: '成功', interrupted: '中断', failed: '失败', running: '处理中' };

  let { aliases = [] } = $props();

  let date = $state(today);
  let to = $state('');
  let alias = $state('');
  let status = $state('');
  let bucket = $state('hour');
  let busy = $state(false);
  let error = $state('');
  let overview = $state(null);
  let trend = $state([]);

  function dayShift(base, days) {
    const d = new Date(base + 'T00:00:00');
    d.setDate(d.getDate() + days);
    return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().slice(0, 10);
  }

  function applyRange(hours) {
    if (!hours) {
      date = today;
      to = '';
      bucket = 'hour';
      return;
    }
    if (hours < 24) {
      date = today;
      to = '';
      bucket = 'hour';
      return;
    }
    to = today;
    date = dayShift(today, -Math.floor(hours / 24) + 1);
    bucket = hours >= 168 ? 'day' : 'hour';
  }

  async function load() {
    if (busy) return;
    busy = true;
    error = '';
    try {
      if (to && (to < date || Date.parse(to) - Date.parse(date) >= 31 * 86400000)) {
        throw new Error('请选择连续的 1 至 31 天。');
      }
      const q = new URLSearchParams({ date });
      for (const [key, value] of Object.entries({ to, alias_id: alias, status })) {
        if (value) q.set(key, value);
      }
      const [summary, buckets] = await Promise.all([
        get('overview?' + q),
        get('trend?' + q + '&bucket=' + bucket)
      ]);
      overview = summary;
      trend = buckets?.items ?? buckets ?? [];
    } catch (e) {
      error = e.message;
      overview = null;
      trend = [];
    } finally {
      busy = false;
    }
  }

  onMount(() => { void load(); });
</script>

<div class="page-fill">
  <PageToolbar title="概览" subtitle="按上海自然日统计请求、延迟与采购费用。">
    {#snippet right()}
      <button onclick={load} disabled={busy}>{busy ? '查询中…' : '刷新'}</button>
    {/snippet}
    {#snippet filters()}
      <QueryBar loading={busy} onSearch={load} onReset={() => { date = today; to = ''; alias = ''; status = ''; void load(); }}>
        <label>起始日<input type="date" bind:value={date} /></label>
        <label>结束日<input type="date" min={date} bind:value={to} /></label>
        <label>模型别名
          <select bind:value={alias}>
            <option value="">全部</option>
            {#each aliases as a}<option value={a.id}>{a.name}</option>{/each}
          </select>
        </label>
        <label>请求状态
          <select bind:value={status}>
            <option value="">全部</option>
            {#each Object.entries(states) as [value, name]}<option {value}>{name}</option>{/each}
          </select>
        </label>
      </QueryBar>
      <div class="range-row">
        {#each ranges as r}
          <button
            class="chip"
            class:active={r.hours === 0 ? date === today && !to : false}
            onclick={() => { applyRange(r.hours); void load(); }}
          >{r.label}</button>
        {/each}
        <span class="record-count">{overview ? overview.date + ' 至 ' + overview.end_date : ''}</span>
      </div>
    {/snippet}
  </PageToolbar>

  {#if error}
    <div class="panel"><EmptyState kind="error" text={error} /></div>
  {:else if overview}
    <div class="metric-grid">
      <div class="metric-card">
        <span>请求 / 尝试</span>
        <strong>{overview.request_count} / {overview.attempt_count}</strong>
        <em>成功率 {percent(overview.success_rate)}</em>
      </div>
      <div class="metric-card">
        <span>首字 P95</span>
        <strong>{overview.first_content_p95_ms == null ? '—' : overview.first_content_p95_ms + ' ms'}</strong>
        <em>{overview.first_content_samples} 条样本</em>
      </div>
      <div class="metric-card">
        <span>已知 Token</span>
        <strong>{tokens(overview.total_tokens)}</strong>
        <em>{overview.missing_usage_count} 次缺用量</em>
      </div>
      <div class="metric-card">
        <span>待核对尝试</span>
        <strong>{overview.pending_count}</strong>
        <em>需按上游账单确认</em>
      </div>
    </div>

    <div class="panel">
      <div class="panel-head">
        <h2>请求量趋势</h2>
        <span class="record-count">按{bucket === 'hour' ? '小时' : '日'}分桶</span>
      </div>
      <div class="panel-body">
        <TrendChart points={trend} />
      </div>
    </div>

    {#if overview.costs?.length}
      <div class="panel">
        <div class="panel-head"><h2>分币种费用</h2></div>
        <div class="table-scroll">
          <table class="data-table">
            <thead><tr><th>币种</th><th>已确认金额</th><th>待核对已知金额</th><th>金额未知笔数</th></tr></thead>
            <tbody>
              {#each overview.costs as c}
                <tr>
                  <td>{c.currency ?? '币种未知'}</td>
                  <td>{money(c.confirmed_amount, c.currency)}</td>
                  <td>{money(c.pending_amount, c.currency)}</td>
                  <td>{c.unknown_count}</td>
                </tr>
              {/each}
            </tbody>
          </table>
        </div>
      </div>
    {/if}
  {:else if !busy}
    <div class="panel"><EmptyState text="没有符合条件的记录" /></div>
  {/if}
</div>

<style>
  .range-row { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; margin-top: 12px; }
  .chip { padding: 5px 12px; font-size: 12px; border-radius: 999px; }
  .chip.active { color: var(--primary); border-color: var(--primary); background: var(--primary-soft); }
  .panel { margin-top: 16px; background: var(--surface); border: 1px solid var(--border-soft); border-radius: 14px; box-shadow: var(--shadow-sm); }
  .panel-head { display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 16px 20px; border-bottom: 1px solid var(--border-soft); }
  .panel-head h2 { margin: 0; font-size: 15px; color: var(--text); }
  .panel-body { padding: 16px 20px 20px; }
  .metric-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(190px, 1fr)); gap: 14px; }
  .metric-card { display: flex; flex-direction: column; gap: 6px; padding: 18px 20px; background: var(--surface); border: 1px solid var(--border-soft); border-radius: 14px; box-shadow: var(--shadow-sm); }
  .metric-card span { color: var(--text-muted); font-size: 12px; }
  .metric-card strong { font-size: 24px; font-weight: 700; color: var(--text); letter-spacing: -.02em; }
  .metric-card em { font-style: normal; color: var(--text-secondary); font-size: 12px; }
</style>
