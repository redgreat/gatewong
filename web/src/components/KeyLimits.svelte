<script>
  let { api, item, canWrite } = $props();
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
      if (resource) await api(path + resource, 'PUT', data);
      limits = await api(path + 'limits');
      budgets = await api(path + 'budgets');
    } catch (failure) {
      error = failure.message;
    } finally {
      busy = false;
    }
  }
</script>

<details ontoggle={event => { if (event.currentTarget.open) void load(); }}>
  <summary>限流与月度预算</summary>
  {#if error}<p role="alert">{error}</p>{/if}
  {#if limits}
    <fieldset disabled={busy || !canWrite || !item.active}>
      <legend>每分钟限额与并发上限（0 表示不限）</legend>
      <form onsubmit={event => { event.preventDefault(); void load('limits', limits); }}>
        <label>RPM<input type="number" required min="0" bind:value={limits.rpm}></label>
        <label>TPM<input type="number" required min="0" bind:value={limits.tpm}></label>
        <label>并发<input type="number" required min="0" bind:value={limits.concurrency}></label>
        {#if canWrite}<button>保存限流</button>{/if}
      </form>
      {#each budgets as row}
        <p>{row.currency} · {labels[row.mode]} · 上限 {row.ceiling} · 已用 {row.spent} · 预留 {row.reserved}
          {row.at_limit && row.mode !== 'off' ? ' · 已达上限' : ''}
          {#if canWrite}
            <button onclick={() => { currency = row.currency; mode = row.mode; ceiling = row.ceiling; }}>编辑</button>
          {/if}
        </p>
      {/each}
      {#if canWrite}
        <form onsubmit={event => { event.preventDefault(); void load('budgets', { currency, mode, ceiling }); }}>
          <label>币种<input required pattern="[A-Z]{3}" bind:value={currency}></label>
          <label>月度上限<input required inputmode="decimal" bind:value={ceiling}></label>
          <label>模式<select bind:value={mode}>
            {#each Object.entries(labels) as [key, label]}<option value={key}>{label}</option>{/each}
          </select></label>
          <button>保存预算</button>
        </form>
      {/if}
    </fieldset>
    <button disabled={busy} onclick={() => load()}>刷新余额</button>
  {/if}
</details>

<style>
  details { margin: 12px 0; }
  summary { cursor: pointer; color: #1d4ed8; }
  fieldset { margin: 12px 0; border: 1px solid #e2e8f0; min-width: 0; }
  form { display: flex; flex-wrap: wrap; align-items: end; gap: 10px; }
  label { display: grid; gap: 4px; }
  input, select, button { font: inherit; border: 1px solid #94a3b8; border-radius: 6px; padding: 6px; }
  input { width: 9rem; }
  button { color: #1d4ed8; background: #eff6ff; cursor: pointer; }
  [role=alert] { color: #991b1b; }
</style>
