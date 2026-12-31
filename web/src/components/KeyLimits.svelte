<script>
  import { onMount } from 'svelte';
  import { get, put, money } from '../api.js';
  import { notify } from '../toast.js';

  // 单个密钥的限流与月度预算：由密钥列表按需展开，展开时才拉取。
  let { item, canWrite = false } = $props();
  let busy = $state(false);
  let error = $state('');
  let limits = $state(null);
  let budgets = $state([]);
  let currency = $state('CNY');
  let mode = $state('soft');
  let ceiling = $state('');
  const labels = { hard: '硬预算', soft: '软预算', off: '已关闭' };

  async function load(resource, data) {
    if (busy) return;
    busy = true;
    error = '';
    const path = 'keys/' + item.id + '/';
    try {
      if (resource) await put(path + resource, data);
      [limits, budgets] = await Promise.all([get(path + 'limits'), get(path + 'budgets')]);
      if (resource === 'limits') notify('限流配置已保存');
      if (resource === 'budgets') notify('月度预算已保存');
      const first = budgets[0];
      if (first) {
        currency = first.currency;
        mode = first.mode;
        ceiling = first.ceiling;
      }
    } catch (failure) {
      error = failure.message;
    } finally {
      busy = false;
    }
  }

  function editable() {
    return canWrite && item.active && !busy;
  }

  // 组件只在展开时挂载，进来即拉取当前限流与预算。
  onMount(() => { void load(); });
</script>

<div class="limits">
  <div class="limits-head">
    <span>限流与月度预算</span>
    <button class="ghost small" disabled={busy} onclick={() => load()}>刷新余额</button>
  </div>

  {#if error}<p class="inline-error">{error}</p>{/if}

  {#if limits}
    <div class="limits-grid">
      <label>RPM<input type="number" min="0" bind:value={limits.rpm} disabled={!editable()} /></label>
      <label>TPM<input type="number" min="0" bind:value={limits.tpm} disabled={!editable()} /></label>
      <label>并发<input type="number" min="0" bind:value={limits.concurrency} disabled={!editable()} /></label>
      {#if canWrite}
        <button class="ghost" disabled={!editable()} onclick={() => load('limits', limits)}>保存限流</button>
      {/if}
    </div>
    <p class="record-count">RPM 统计最近 60 秒准入次数，TPM 含在途预估，0 表示不限。</p>

    {#each budgets as row}
      <div class="budget-row">
        <span class="pill">{row.currency}</span>
        <span>{labels[row.mode]}</span>
        <span>上限 {money(row.ceiling)}</span>
        <span>已用 {money(row.spent)}</span>
        <span>预留 {money(row.reserved)}</span>
        {#if row.at_limit && row.mode !== 'off'}<span class="pill danger">已达上限</span>{/if}
        {#if canWrite}
          <button class="link-button" onclick={() => { currency = row.currency; mode = row.mode; ceiling = row.ceiling; }}>编辑</button>
        {/if}
      </div>
    {/each}

    {#if canWrite}
      <div class="limits-grid">
        <label>币种<input pattern="[A-Z]{3}" bind:value={currency} disabled={!editable()} /></label>
        <label>月度上限<input inputmode="decimal" bind:value={ceiling} disabled={!editable()} /></label>
        <label>模式
          <select bind:value={mode} disabled={!editable()}>
            {#each Object.entries(labels) as [key, label]}<option value={key}>{label}</option>{/each}
          </select>
        </label>
        <button class="ghost" disabled={!editable()} onclick={() => load('budgets', { currency, mode, ceiling })}>保存预算</button>
      </div>
    {/if}
  {:else if busy}
    <p class="record-count">正在读取限流与预算…</p>
  {:else}
    <button class="ghost" disabled={busy} onclick={() => load()}>重新加载限流与预算</button>
  {/if}
</div>

<style>
  .limits { padding: 16px 18px; display: flex; flex-direction: column; gap: 12px; }
  .limits-head { display: flex; align-items: center; justify-content: space-between; font-size: 13px; font-weight: 650; color: var(--text); }
  .limits-grid { display: flex; flex-wrap: wrap; align-items: flex-end; gap: 12px; }
  .limits-grid label { display: flex; flex-direction: column; gap: 6px; color: var(--text-secondary); font-size: 12px; }
  .limits-grid input { width: 10rem; }
  .budget-row { display: flex; flex-wrap: wrap; align-items: center; gap: 12px; font-size: 13px; color: var(--text-secondary); }
  .pill.danger { color: var(--danger); background: color-mix(in srgb, var(--danger) 12%, transparent); }
  .ghost.small { padding: 6px 10px; font-size: 12px; }
</style>
