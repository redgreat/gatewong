<script>
  import { onMount } from 'svelte';
  import { get } from '../api.js';
  import TrendChart from '../components/TrendChart.svelte';

  // 概览：整屏只放一张请求量趋势图，区间切换收在图表右上角。
  const today = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Asia/Shanghai' }).format(new Date());
  const ranges = [
    { label: '今天', hours: 0 },
    { label: '6 小时', hours: 6 },
    { label: '24 小时', hours: 24 },
    { label: '7 天', hours: 168 },
    { label: '30 天', hours: 720 }
  ];

  let date = $state(today);
  let to = $state('');
  let bucket = $state('hour');
  let range = $state(0);
  let busy = $state(false);
  let error = $state('');
  let points = $state([]);

  function dayShift(base, days) {
    const d = new Date(base + 'T00:00:00');
    d.setDate(d.getDate() + days);
    return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().slice(0, 10);
  }

  function applyRange(hours) {
    range = hours;
    if (!hours || hours < 24) {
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
      const q = new URLSearchParams({ date, bucket });
      if (to) q.set('to', to);
      const result = await get('trend?' + q);
      points = result?.items ?? [];
    } catch (e) {
      error = e.message;
      points = [];
    } finally {
      busy = false;
    }
  }

  function pick(hours) {
    applyRange(hours);
    void load();
  }

  onMount(() => { void load(); });
</script>

<div class="overview">
  <div class="chart-head">
    <div class="chart-title">
      <h1>请求量趋势</h1>
      <span class="record-count">
        {date}{to && to !== date ? ' 至 ' + to : ''} · 按{bucket === 'hour' ? '小时' : '日'}分桶
      </span>
    </div>
    <div class="range-row">
      {#each ranges as r}
        <button class="chip" class:active={range === r.hours} onclick={() => pick(r.hours)}>{r.label}</button>
      {/each}
      <button class="icon-button" aria-label="刷新" title="刷新" onclick={load} disabled={busy}>
        <span class={busy ? 'rotated' : ''}>⟳</span>
      </button>
    </div>
  </div>

  <div class="chart-body" class:table-busy={busy}>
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
  .overview { display: flex; flex-direction: column; height: 100%; }
  .chart-head { display: flex; align-items: center; justify-content: space-between; gap: 16px; flex-wrap: wrap; margin-bottom: 14px; }
  .chart-title { display: flex; align-items: baseline; gap: 12px; flex-wrap: wrap; }
  .chart-title h1 { margin: 0; font-size: 19px; font-weight: 700; letter-spacing: -.02em; color: var(--text); }
  .range-row { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .chip { padding: 5px 12px; font-size: 12px; border-radius: 999px; }
  .chip.active { color: var(--primary); border-color: var(--primary); background: var(--primary-soft); }
  .chart-body { flex: 1; display: flex; align-items: center; justify-content: center; padding: 24px; background: var(--surface); border: 1px solid var(--border-soft); border-radius: 16px; box-shadow: var(--shadow-sm); }
  .chart-body :global(.trend) { width: 100%; }
  .empty { color: var(--text-muted); font-size: 14px; }
</style>
