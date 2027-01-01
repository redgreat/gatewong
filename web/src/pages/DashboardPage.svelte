<script>
  import { onMount } from 'svelte';
  import { RefreshCw } from '@lucide/svelte';
  import { get } from '../api.js';
  import TrendChart from '../components/TrendChart.svelte';

  // 概览：整屏只放一张请求量趋势图，区间切换收在右上角。
  const today = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Asia/Shanghai' }).format(new Date());
  const ranges = [
    { key: 'today', label: '今天', days: 0, bucket: 'hour' },
    { key: 'yesterday', label: '昨天', days: -1, bucket: 'hour' },
    { key: '7d', label: '近 7 天', days: -6, bucket: 'day' },
    { key: '30d', label: '近 30 天', days: -29, bucket: 'day' }
  ];

  let rangeKey = $state('today');
  let date = $state(today);
  let to = $state('');
  let bucket = $state('hour');
  let busy = $state(false);
  let error = $state('');
  let points = $state([]);
  let overview = $state(null);

  function dayShift(base, days) {
    const d = new Date(base + 'T00:00:00');
    d.setDate(d.getDate() + days);
    return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().slice(0, 10);
  }

  function applyRange(item) {
    rangeKey = item.key;
    bucket = item.bucket;
    if (item.key === 'today') {
      date = today;
      to = '';
    } else if (item.key === 'yesterday') {
      date = dayShift(today, -1);
      to = date;
    } else {
      date = dayShift(today, item.days);
      to = today;
    }
  }

  async function load() {
    if (busy) return;
    busy = true;
    error = '';
    try {
      const q = new URLSearchParams({ date, bucket });
      if (to) q.set('to', to);
      const [trend, summary] = await Promise.all([get('trend?' + q), get('overview?' + q)]);
      overview = summary;
      points = trend?.items ?? [];
    } catch (e) {
      error = e.message;
      points = [];
      overview = null;
    } finally {
      busy = false;
    }
  }

  function pick(item) {
    if (busy) return;
    applyRange(item);
    void load();
  }

  onMount(() => { void load(); });
</script>

<div class="overview">
  <div class="range-row">
    {#if overview}
      <div class="range-summary">
        请求 {overview.request_count} · 尝试 {overview.attempt_count} · 待核对 {overview.pending_count} · 首字 P95 {overview.first_content_p95_ms == null ? '—' : overview.first_content_p95_ms + ' ms'}（{overview.first_content_samples} 个样本）
      </div>
    {/if}
    {#each ranges as r}
      <button disabled={busy} class={['chip', { 'active': rangeKey === r.key }]} onclick={() => pick(r)}>{r.label}</button>
    {/each}
    <button class="icon-button" aria-label="刷新" title="刷新" onclick={load} disabled={busy}>
      <RefreshCw size={16} class={busy ? 'rotated' : ''} />
    </button>
  </div>

  <div class={['chart-body', { 'table-busy': busy }]}>
    {#if error}
      <p class="empty">{error}</p>
    {:else if points.length}
      <TrendChart {points} height={520} />
    {:else}
      <p class="empty">该区间没有请求</p>
    {/if}
  </div>
</div>

<style>
  .overview { display: flex; flex-direction: column; height: 100%; gap: 12px; }
  .range-summary { margin-right: auto; color: var(--text-secondary); font-size: 13px; }
  .range-row { display: flex; align-items: center; justify-content: flex-end; gap: 8px; flex-wrap: wrap; }
  .chip { padding: 5px 12px; font-size: 12px; border-radius: 999px; }
  .chip.active { color: var(--primary); border-color: var(--primary); background: var(--primary-soft); }
  .chart-body { flex: 1; display: flex; align-items: center; justify-content: center; padding: 20px; background: var(--surface); border: 1px solid var(--border-soft); border-radius: 16px; box-shadow: var(--shadow-sm); }
  .chart-body :global(.trend) { width: 100%; }
  .empty { color: var(--text-muted); font-size: 14px; }
</style>
