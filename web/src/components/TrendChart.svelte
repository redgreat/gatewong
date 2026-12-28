<script>
  // 趋势折线图：纯 SVG 绘制，不引入图表依赖。数据为按桶聚合的请求数与成功率。
  let { points = [], height = 220 } = $props();

  const WIDTH = 720;
  const PAD = { top: 16, right: 12, bottom: 26, left: 40 };

  let max = $derived(Math.max(1, ...points.map((p) => p.request_count)));
  let innerW = $derived(WIDTH - PAD.left - PAD.right);
  let innerH = $derived(height - PAD.top - PAD.bottom);

  function x(index) {
    if (points.length <= 1) return PAD.left + innerW / 2;
    return PAD.left + (index / (points.length - 1)) * innerW;
  }

  function y(value) {
    return PAD.top + innerH - (value / max) * innerH;
  }

  let line = $derived(
    points.map((p, i) => `${i === 0 ? 'M' : 'L'}${x(i).toFixed(1)},${y(p.request_count).toFixed(1)}`).join(' ')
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

  let labelEvery = $derived(Math.max(1, Math.ceil(points.length / 8)));

  function label(point) {
    const text = String(point.bucket ?? '');
    // 按小时分桶时只显示时分，按日分桶时显示月-日。
    if (text.length >= 16) return text.slice(11, 16);
    if (text.length >= 10) return text.slice(5, 10);
    return text;
  }
</script>

{#if points.length}
  <div class="trend">
    <svg viewBox={`0 0 ${WIDTH} ${height}`} preserveAspectRatio="none" role="img" aria-label="请求量趋势">
      {#each grid as g}
        <line x1={PAD.left} x2={WIDTH - PAD.right} y1={g.y} y2={g.y} class="grid-line" />
        <text x={PAD.left - 8} y={g.y + 4} class="axis-label" text-anchor="end">{g.value}</text>
      {/each}
      {#if area}<path d={area} class="area" />{/if}
      {#if line}<path d={line} class="line" />{/if}
      {#each points as p, i}
        {#if i % labelEvery === 0}
          <text x={x(i)} y={height - 8} class="axis-label" text-anchor="middle">{label(p)}</text>
        {/if}
      {/each}
    </svg>
    <p class="trend-note">峰值 {max} 次请求 · 共 {points.length} 个时间桶</p>
  </div>
{:else}
  <p class="record-count">该区间没有请求</p>
{/if}

<style>
  .trend { width: 100%; }
  svg { width: 100%; height: auto; display: block; }
  .grid-line { stroke: var(--border-soft); stroke-width: 1; }
  .axis-label { fill: var(--text-muted); font-size: 10px; }
  .line { fill: none; stroke: var(--primary); stroke-width: 2; stroke-linejoin: round; stroke-linecap: round; }
  .area { fill: color-mix(in srgb, var(--primary) 14%, transparent); stroke: none; }
  .trend-note { margin: 6px 0 0; color: var(--text-muted); font-size: 12px; text-align: right; }
</style>
