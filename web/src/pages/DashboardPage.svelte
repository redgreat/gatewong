<script>
  import { onMount } from 'svelte';
  import { get } from '../api.js';
  import { money, tokens, percent } from '../api.js';
  import PageCard from '../components/PageCard.svelte';
  import EmptyState from '../components/EmptyState.svelte';

  // 概览页：按日查看请求量、成功率、首字延迟、Token 与费用汇总。
  const today = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Asia/Shanghai' }).format(new Date());

  let { aliases = [] } = $props();

  let date = $state(today);
  let to = $state('');
  let alias = $state('');
  let status = $state('');
  let busy = $state(false);
  let error = $state('');
  let overview = $state(null);

  const states = { completed: '成功', interrupted: '中断', failed: '失败', running: '处理中' };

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
      overview = await get('overview?' + q);
    } catch (e) {
      error = e.message;
      overview = null;
    } finally {
      busy = false;
    }
  }

  onMount(() => { void load(); });
</script>

<div class="page-body">
  <PageCard eyebrow="Overview" title="运营概览" description="按上海自然日统计请求、尝试、延迟与采购费用。">
    <div class="toolbar">
      <label>起始日 · 上海时间<input type="date" bind:value={date} required /></label>
      <label>结束日（默认同日）<input type="date" min={date} bind:value={to} /></label>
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
      <div class="toolbar-right">
        <button onclick={load} disabled={busy}>{busy ? '查询中…' : '查询'}</button>
      </div>
    </div>

    {#if error}
      <div class="page-pad"><EmptyState kind="error" text={error} /></div>
    {:else if overview}
      <div class="page-pad">
        <p class="record-count">{overview.date} 至 {overview.end_date} · 最长 31 天</p>

        <div class="metric-grid">
          <div class="metric-card">
            <span>请求 / 尝试</span>
            <strong>{overview.request_count} / {overview.attempt_count}</strong>
          </div>
          <div class="metric-card">
            <span>成功率</span>
            <strong>{percent(overview.success_rate)}</strong>
          </div>
          <div class="metric-card">
            <span>首字 P95 · {overview.first_content_samples} 条样本</span>
            <strong>{overview.first_content_p95_ms == null ? '—' : overview.first_content_p95_ms + ' ms'}</strong>
          </div>
          <div class="metric-card">
            <span>已知 Token</span>
            <strong>{tokens(overview.total_tokens)}</strong>
          </div>
          <div class="metric-card">
            <span>待核对尝试</span>
            <strong>{overview.pending_count}</strong>
          </div>
        </div>

        {#if overview.missing_usage_count}
          <p class="record-count">{overview.missing_usage_count} 次尝试缺少完整 Token 数。</p>
        {/if}

        {#if overview.costs?.length}
          <div class="table-scroll">
            <table class="data-table">
              <thead>
                <tr><th>币种</th><th>已确认金额</th><th>待核对已知金额</th><th>金额未知笔数</th></tr>
              </thead>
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
        {/if}
      </div>
    {:else if !busy}
      <div class="page-pad"><EmptyState text="没有符合条件的记录" /></div>
    {/if}
  </PageCard>
</div>

<style>
  .page-pad { padding: 18px 24px 22px; display: flex; flex-direction: column; gap: 16px; }
</style>
