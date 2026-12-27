<script>
  import { onMount } from 'svelte';

  let { api, canWrite, channels, models, aliases, refresh, onReconciled } = $props();
  let policies = $state([]);
  let versions = $state([]);
  let reviews = $state([]);
  let costs = $state([]);
  let policy = $state('');
  let busy = $state(false);
  let error = $state('');
  let periods = $state([period()]);
  const prices = [
    ['input_price', '输入'], ['output_price', '输出'], ['cache_read_price', '缓存读'],
    ['cache_write_price', '缓存写'], ['reasoning_price', '推理']
  ];

  function period() {
    return { day_type: 'ALL', start_min: 0, end_min: 1440, input_price: '', output_price: '' };
  }

  async function run(task) {
    if (busy) return;
    busy = true;
    error = '';
    try { await task(); }
    catch (failure) { error = failure.message; }
    finally { busy = false; }
  }

  async function history() {
    versions = policy ? await api('price-policies/' + policy + '/versions') : [];
  }

  async function load() {
    policies = await api('price-policies');
    [costs, reviews] = await Promise.all([api('costs'), api('reconciliation')]);
    await history();
  }

  function reconcile(event, item) {
    event.preventDefault();
    const data = Object.fromEntries(new FormData(event.currentTarget));
    if (!confirm('按上游账单确认采购金额 ' + data.amount + ' ' + data.currency + ' 并调整预算？提交后无法覆盖。')) return;
    void run(async () => {
      await api('requests/' + item.request_id + '/reconcile', 'POST', { ...data, seq: item.seq });
      await Promise.all([load(), onReconciled()]);
    });
  }

  function create(event) {
    event.preventDefault();
    const form = event.currentTarget;
    void run(async () => {
      const item = await api('price-policies', 'POST', { name: new FormData(form).get('name') });
      policy = item.id;
      form.reset();
      await load();
    });
  }

  function publish(event) {
    event.preventDefault();
    const data = Object.fromEntries(new FormData(event.currentTarget));
    data.effective_at = data.effective_at ? new Date(data.effective_at).toISOString() : null;
    data.periods = periods.map(row => Object.fromEntries(Object.entries(row).filter(([, value]) => value !== '')));
    void run(async () => {
      await api('price-policies/' + policy + '/versions', 'POST', data);
      await history();
    });
  }

  function bindPolicy(path, value) {
    void run(async () => {
      await api(path + '/price-policy', 'PUT', { policy_id: value || null });
      await refresh();
    });
  }

  onMount(() => { void run(load); });
</script>

<fieldset disabled={busy}>
  <legend>价格策略与成本</legend>
  {#if error}<p role="alert">{error}</p>{/if}
  {#if canWrite}
    <form onsubmit={create}>
      <label>策略名称<input name="name" required></label>
      <button>创建策略</button>
    </form>
  {/if}
  <label>查看策略
    <select value={policy} onchange={event => { policy = event.currentTarget.value; void run(history); }}>
      <option value="">请选择</option>
      {#each policies as item}<option value={item.id}>{item.name}</option>{/each}
    </select>
  </label>
  {#if policy}
    {#each versions as version}
      <details>
        <summary>版本 {version.version} · {version.currency} · {version.timezone} · {version.effective_at}</summary>
        {#each version.periods as row}
          <p>{row.day_type} {row.start_min}–{row.end_min} 分钟
            {#each prices as [key, label]}{#if row[key]} {label} {row[key]}{/if}{/each}
          </p>
        {/each}
      </details>
    {/each}
    {#if canWrite}
      <form onsubmit={publish}>
        <label>币种<input name="currency" value="CNY" required pattern="[A-Z]{3}"></label>
        <label>时区<input name="timezone" value="Asia/Shanghai" required></label>
        <label>生效时间（本机时间，留空立即生效）<input type="datetime-local" name="effective_at"></label>
        <p>时段按策略时区的午夜起算，单位为分钟。单价按每百万 Token 填写。</p>
        {#each periods as row, i}
          <div>
            <label>日期<select bind:value={row.day_type}>
              <option value="ALL">每天</option><option value="WORKDAY">工作日</option><option value="WEEKEND">周末</option>
            </select></label>
            <label>开始<input type="number" min="0" max="1439" required bind:value={row.start_min}></label>
            <label>结束<input type="number" min="1" max="1440" required bind:value={row.end_min}></label>
            {#each prices as [key, label], j}
              <label>{label}<input inputmode="decimal" required={j < 2} bind:value={row[key]}></label>
            {/each}
            <button type="button" onclick={() => periods.splice(i, 1)}>移除</button>
          </div>
        {/each}
        <button type="button" onclick={() => periods.push(period())}>添加时段</button>
        <button disabled={!periods.length}>发布新版本</button>
      </form>
    {/if}
  {/if}
  {#each [...models, ...aliases] as item (item.id)}
    <label>
      {item.channel_id ? '采购 · ' + channels.find(c => c.id === item.channel_id)?.name + ' / ' + item.upstream_model : '参考 · ' + item.name}
      <select disabled={!canWrite} value={item.price_policy_id || ''}
        onchange={event => bindPolicy((item.channel_id ? 'channel-models/' : 'aliases/') + item.id, event.currentTarget.value)}>
        <option value="">未绑定</option>
        {#each policies as option}<option value={option.id}>{option.name}</option>{/each}
      </select>
    </label>
  {/each}
  <h3>采购账单核对</h3>
  {#each reviews as item (item.request_id + '/' + item.seq)}
    <details>
      <summary>{item.confirmed_amount === null ? '待核对' : '已核对'} · {item.request_id} · 尝试 {item.seq} · {item.failure_reason ?? item.attempt_status}</summary>
      <p>{item.started_at} · 渠道模型 {item.channel_model_id} · 原金额 {item.original_amount ?? '未知'} {item.currency ?? ''}</p>
      {#if item.reservation_state}<p>账期 {item.period} · 预留记录 {item.reservation_amount} · {item.reservation_state}</p>{/if}
      {#if item.confirmed_amount !== null}
        <p>确认 {item.confirmed_amount} {item.currency} · 凭据 {item.evidence} · {item.actor_id} · {item.corrected_at}</p>
      {:else if canWrite}
        <form onsubmit={event => reconcile(event, item)}>
          <label>币种<input name="currency" required value={item.currency ?? ''} readonly={!!item.currency} pattern="[A-Z]{3}" /></label>
          <label>账单金额<input name="amount" required inputmode="decimal" /></label>
          <label>上游账单编号<input name="evidence" maxlength="100" required /></label>
          <button disabled={busy}>确认并修复预算</button>
        </form>
      {/if}
    </details>
  {:else}
    <p>暂无核对记录</p>
  {/each}
  <h3>最近费用明细</h3>
  <button onclick={() => run(load)}>刷新明细</button>
  {#each costs as cost}
    <details>
      <summary>尝试 {cost.seq} · {cost.kind === 'purchase' ? '采购' : '参考'} · {cost.confirmed_amount ?? cost.amount ?? '待确认'} {cost.confirmed_currency ?? cost.currency ?? ''} · {cost.confirmed_amount != null ? '已核对' : cost.status} · {cost.request_id}</summary>
      <p>{models.find(model => model.id === cost.channel_model_id)?.upstream_model} · {cost.attempt_status} {cost.failure_reason ?? ''}</p>
      <p>{cost.started_at} · {cost.usage_source} · 输入 {cost.usage?.prompt_tokens ?? '未知'} · 输出 {cost.usage?.completion_tokens ?? '未知'}</p>
      {#if cost.price}<p>版本 {cost.price.version} · {cost.price.day_type} · {cost.price.start_min}–{cost.price.end_min} 分钟</p>{/if}
      {#each Object.entries(cost.items ?? {}) as [key, amount]}<span>{key} {amount} </span>{/each}
    </details>
  {/each}
</fieldset>

<style>
  fieldset { min-width: 0; margin: 12px 0; padding: 16px; border: 1px solid #e2e8f0; border-radius: 10px; background: white; }
  legend { font-weight: 650; }
  label { display: inline-grid; gap: 4px; margin: 6px; }
  input, select, button { font: inherit; border: 1px solid #94a3b8; padding: 6px; border-radius: 6px; }
  div input { width: 6rem; }
  button { color: #1d4ed8; background: #eff6ff; cursor: pointer; }
  details { margin: 10px 0; overflow-wrap: anywhere; }
  [role=alert] { color: #991b1b; }
</style>
