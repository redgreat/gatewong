<script>
  // 趋势图：纯 SVG 绘制，不引入图表依赖。左轴为请求数，右轴为成功率，
  // 宽度跟随容器测量，避免 viewBox 拉伸导致文字变形；悬浮或方向键可查看单桶明细。
  import { tokens } from '../api.js';

  let { points = [], height = 280 } = $props();

  let width = $state(720);
  let active = $state(-1);

  const PAD = { top: 18, right: 48, bottom: 28, left: 46 };

  let chartWidth = $derived(Math.max(320, width));
  let max = $derived(Math.max(1, ...points.map((p) => Number(p.request_count) || 0)));
  let innerW = $derived(chartWidth - PAD.left - PAD.right);
  let innerH = $derived(height - PAD.top - PAD.bottom);

  function x(index) {
    if (points.length <= 1) return PAD.left + innerW / 2;
    return PAD.left + (index / (points.length - 1)) * innerW;
  }

  function y(value) {
    return PAD.top + innerH - ((Number(value) || 0) / max) * innerH;
  }

  function yRate(value) {
    const clamped = Math.max(0, Math.min(100, Number(value) || 0));
    return PAD.top + innerH - (clamped / 100) * innerH;
  }

  function successRate(point) {
    const total = Number(point.request_count) || 0;
    return total ? ((Number(point.success_count) || 0) / total) * 100 : 0;
  }

  let line = $derived(
    points.map((p, i) => `${i === 0 ? 'M' : 'L'}${x(i).toFixed(1)},${y(p.request_count).toFixed(1)}`).join(' ')
  );

  // 无请求的时间桶不画成功率，避免折线被拉到 0% 造成误导。
  let rateLine = $derived(
    points
      .map((p, i) => ({ p, i }))
      .filter(({ p }) => Number(p.request_count) > 0)
      .map(({ p, i }, index) => `${index === 0 ? 'M' : 'L'}${x(i).toFixed(1)},${yRate(successRate(p)).toFixed(1)}`)
      .join(' ')
  );

  let area = $derived(
    points.length
      ? `${line} L${x(points.length - 1).toFixed(1)},${PAD.top + innerH} L${x(0).toFixed(1)},${PAD.top + innerH} Z`
      : ''
  );

  // 纵轴只画 4 条网格线，取值按最大值均分。
  let grid = $derived(
    [0, 1, 2, 3, 4].map((i) => {
      const value = (max / 4) * i;
      return { value: Math.round(value), y: y(value) };
    })
  );

  let rateTicks = [
    { value: 100, y: yRate(100) },
    { value: 50, y: yRate(50) },
    { value: 0, y: yRate(0) }
  ];

  let labelEvery = $derived(
    Math.max(1, Math.ceil(points.length / Math.max(2, Math.floor(innerW / 84))))
  );

  let activePoint = $derived(active >= 0 && active < points.length ? points[active] : null);
  let selected = $derived(activePoint ?? points[0]);
  let tooltipLeft = $derived(
    activePoint ? Math.min(Math.max(x(active), 96), Math.max(96, chartWidth - 96)) : 0
  );
  let tooltipTop = $derived(activePoint ? Math.max(56, y(activePoint.request_count) - 14) : 0);

  let gradientId = 'trend-fill-' + Math.random().toString(36).slice(2, 8);

  function bucketLabel(point) {
    const text = String(point.bucket ?? '');
    if (text.length >= 16) return text.slice(11, 16);
    if (text.length >= 10) return text.slice(5, 10);
    return text;
  }

  function fullBucket(point) {
    const text = String(point.bucket ?? '');
    return text.length > 16 ? text.slice(0, 16) : text;
  }

  function locate(event) {
    const rect = event.currentTarget.getBoundingClientRect();
    if (!rect.width) return;
    const px = ((event.clientX - rect.left) / rect.width) * chartWidth;
    if (points.length <= 1) {
      active = 0;
      return;
    }
    const ratio = (px - PAD.left) / innerW;
    active = Math.max(0, Math.min(points.length - 1, Math.round(ratio * (points.length - 1))));
  }

  function onKeydown(event) {
    if (!points.length) return;
    if (event.key === 'Home' || event.key === 'End') {
      event.preventDefault();
      active = event.key === 'Home' ? 0 : points.length - 1;
    } else if (['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown'].includes(event.key)) {
      event.preventDefault();
      const step = ['ArrowLeft', 'ArrowDown'].includes(event.key) ? -1 : 1;
      const start = active < 0 ? (step > 0 ? -1 : points.length) : active;
      active = Math.max(0, Math.min(points.length - 1, start + step));
    } else if (event.key === 'Escape') {
      active = -1;
    }
  }
</script>

{#if points.length}
  <div class="trend" bind:clientWidth={width}>
    <div class="trend-legend">
      <span class="legend-item"><i class="swatch request"></i>请求数</span>
      <span class="legend-item"><i class="swatch rate"></i>成功率</span>
    </div>
    <div class="trend-canvas">
      <svg
        viewBox={`0 0 ${chartWidth} ${height}`}
        width={chartWidth}
        height={height}
        role="slider"
        aria-valuemin="1"
        aria-valuemax={points.length}
        aria-valuenow={activePoint ? active + 1 : 1}
        aria-valuetext={fullBucket(selected) + '，请求 ' + selected.request_count + '，成功率 ' + successRate(selected).toFixed(1) + '%'}
        onfocus={() => { if (!activePoint) active = 0; }}
        onblur={() => (active = -1)}
        aria-label="请求量与成功率趋势，可用左右方向键查看各时间桶"
        tabindex="0"
        onkeydown={onKeydown}
        onpointermove={locate}
        onpointerdown={locate}
        onpointerleave={() => (active = -1)}
      >
        <defs>
          <linearGradient id={gradientId} x1="0" y1="0" x2="0" y2="1">
            <stop offset="0%" class="fill-top" />
            <stop offset="100%" class="fill-bottom" />
          </linearGradient>
        </defs>

        {#each grid as g}
          <line x1={PAD.left} x2={chartWidth - PAD.right} y1={g.y} y2={g.y} class="grid-line" />
          <text x={PAD.left - 10} y={g.y + 4} class="axis-label" text-anchor="end">{g.value}</text>
        {/each}
        {#each rateTicks as tick}
          <text x={chartWidth - PAD.right + 10} y={tick.y + 4} class="axis-label rate-label" text-anchor="start">{tick.value}%</text>
        {/each}

        {#if area}<path d={area} fill={`url(#${gradientId})`} class="area" />{/if}
        {#if line}<path d={line} class="line" />{/if}
        {#if rateLine}<path d={rateLine} class="rate-line" />{/if}

        {#each points as p, i}
          {#if i % labelEvery === 0 || i === points.length - 1}
            <text x={x(i)} y={height - 8} class="axis-label" text-anchor="middle">{bucketLabel(p)}</text>
          {/if}
        {/each}

        {#if activePoint}
          <line x1={x(active)} x2={x(active)} y1={PAD.top} y2={PAD.top + innerH} class="guide" />
          <circle cx={x(active)} cy={y(activePoint.request_count)} r="4.5" class="active-dot" />
          <circle cx={x(active)} cy={yRate(successRate(activePoint))} r="3.5" class="active-dot rate" />
        {/if}

        <rect x={PAD.left} y={PAD.top} width={innerW} height={innerH} class="hit" />
      </svg>

      {#if activePoint}
        <div class="trend-tip" style:left={`${tooltipLeft}px`} style:top={`${tooltipTop}px`}>
          <strong>{fullBucket(activePoint)}</strong>
          <span>请求 <b>{activePoint.request_count}</b></span>
          <span>成功率 <b>{successRate(activePoint).toFixed(1)}%</b></span>
          <span>首字 P95 <b>{activePoint.first_content_p95_ms == null ? '—' : activePoint.first_content_p95_ms + ' ms'}</b></span>
          <span>Token <b>{tokens(activePoint.total_tokens ?? 0)}</b></span>
        </div>
      {/if}
    </div>
    <p class="trend-note">峰值 {max} 次请求 · 共 {points.length} 个时间桶</p>
  </div>
{:else}
  <p class="record-count">该区间没有请求</p>
{/if}

<style>
  .trend { width: 100%; min-width: 0; }
  .trend-legend { display: flex; align-items: center; gap: 16px; margin-bottom: 6px; color: var(--text-secondary); font-size: 12px; }
  .legend-item { display: inline-flex; align-items: center; gap: 6px; }
  .swatch { display: inline-block; width: 14px; height: 3px; border-radius: 2px; }
  .swatch.request { background: var(--primary); }
  .swatch.rate { background: var(--success); opacity: .85; }
  .trend-canvas { position: relative; width: 100%; }
  svg { display: block; max-width: 100%; outline: none; touch-action: pan-y; }
  svg:focus-visible { outline: 2px solid color-mix(in srgb, var(--primary) 65%, transparent); outline-offset: 4px; border-radius: 8px; }
  .grid-line { stroke: var(--border-soft); stroke-width: 1; }
  .axis-label { fill: var(--text-muted); font-size: 11px; }
  .rate-label { fill: color-mix(in srgb, var(--success) 72%, var(--text-muted)); }
  .line { fill: none; stroke: var(--primary); stroke-width: 2.5; stroke-linejoin: round; stroke-linecap: round; }
  .rate-line { fill: none; stroke: var(--success); stroke-width: 1.6; stroke-dasharray: 4 4; stroke-linejoin: round; stroke-linecap: round; opacity: .8; }
  .area { stroke: none; }
  .fill-top { stop-color: var(--primary); stop-opacity: .28; }
  .fill-bottom { stop-color: var(--primary); stop-opacity: 0; }
  .guide { stroke: var(--border); stroke-width: 1; stroke-dasharray: 3 3; }
  .active-dot { fill: var(--surface); stroke: var(--primary); stroke-width: 2.5; }
  .active-dot.rate { stroke: var(--success); }
  .hit { fill: transparent; cursor: crosshair; }
  .trend-tip {
    position: absolute;
    z-index: 2;
    display: grid;
    gap: 3px;
    min-width: 168px;
    padding: 9px 11px;
    transform: translate(-50%, -100%);
    pointer-events: none;
    color: var(--text-secondary);
    background: var(--surface-raised);
    border: 1px solid var(--border);
    border-radius: 9px;
    box-shadow: var(--shadow-sm);
    font-size: 12px;
    line-height: 1.45;
    white-space: nowrap;
  }
  .trend-tip strong { color: var(--text); font-size: 12px; margin-bottom: 2px; }
  .trend-tip b { color: var(--text); font-weight: 650; font-variant-numeric: tabular-nums; }
  .trend-note { margin: 8px 0 0; color: var(--text-muted); font-size: 12px; text-align: right; }
</style>
