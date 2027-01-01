<script>
  import { onMount, tick } from 'svelte';
  import { Plus, Tags, Trash2, Inbox } from '@lucide/svelte';
  import { get, post, put, dateTime } from '../api.js';
  import { notify } from '../toast.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import QueryBar from '../components/QueryBar.svelte';
  import Drawer from '../components/Drawer.svelte';
  import Modal from '../components/Modal.svelte';
  import Pager from '../components/Pager.svelte';

  // 价格策略：列表只展示策略本身，版本与发布表单收在右侧抽屉里。
  const dayTypes = { ALL: '每天', WORKDAY: '工作日', WEEKEND: '周末' };
  const prices = [
    ['input_price', '输入'],
    ['output_price', '输出'],
    ['cache_read_price', '缓存读'],
    ['cache_write_price', '缓存写'],
    ['reasoning_price', '推理']
  ];

  function minutesText(value) {
    const total = Math.max(0, Number(value) || 0);
    const hours = String(Math.floor(total / 60)).padStart(2, '0');
    const minutes = String(total % 60).padStart(2, '0');
    return `${hours}:${minutes}`;
  }

  let { canWrite = false, channels = [], models = [], aliases = [], onCatalogChange = () => {} } = $props();

  let policies = $state([]);
  let versions = $state([]);
  let bindings = $state([]);
  let policy = $state(null);
  let keyword = $state('');
  $effect(() => { keyword; page = 1; counted = false; });
  let busy = $state(false);
  let creating = $state(false);
  let versionCounts = $state({});
  let policyName = $state('');
  let periods = $state([period()]);
  let publishForm = $state({ currency: 'CNY', timezone: 'Asia/Shanghai', effective_at: '' });

  let filtered = $derived(
    keyword ? policies.filter((item) => item.name.toLowerCase().includes(keyword.toLowerCase())) : policies
  );

  function period() {
    return { day_type: 'ALL', start_min: 0, end_min: 1440, input_price: '', output_price: '' };
  }

  const PAGE_SIZE = 10;
  let page = $state(1);
  let counted = $state(false);
  let paged = $derived(filtered.slice((page - 1) * PAGE_SIZE, page * PAGE_SIZE));

  async function run(task) {
    if (busy) return;
    busy = true;
    try {
      await task();
    } catch (failure) {
      notify(failure.message, 'error');
    } finally {
      busy = false;
    }
  }

  async function load() {
    policies = await get('price-policies');
  }

  async function loadDetail(item) {
    policy = item;
    versions = await get('price-policies/' + item.id + '/versions');
    versionCounts = { ...versionCounts, [item.id]: versions.length };
    bindings = [
      ...models
        .filter((m) => m.price_policy_id === item.id)
        .map((m) => ({
          key: '采购 · ' + (channels.find((c) => c.id === m.channel_id)?.name ?? '') + ' / ' + m.upstream_model,
          path: 'channel-models/' + m.id
        })),
      ...aliases
        .filter((a) => a.price_policy_id === item.id)
        .map((a) => ({ key: '参考 · ' + a.name, path: 'aliases/' + a.id }))
    ];
    periods = [period()];
    publishForm = { currency: 'CNY', timezone: 'Asia/Shanghai', effective_at: '' };
  }

  function open(item) {
    return run(() => loadDetail(item));
  }

  async function createPolicy() {
    if (!policyName.trim()) return;
    await run(async () => {
      const item = await post('price-policies', { name: policyName.trim() });
      policyName = '';
      creating = false;
      await load();
      await loadDetail(item);
      notify('策略已创建');
    });
  }

  async function publish() {
    if (!policy || !periods.length) return;
    await run(async () => {
      const data = { ...publishForm };
      data.effective_at = data.effective_at ? new Date(data.effective_at).toISOString() : null;
      data.periods = periods.map((row) =>
        Object.fromEntries(Object.entries(row).filter(([, value]) => value !== ''))
      );
      await post('price-policies/' + policy.id + '/versions', data);
      versions = await get('price-policies/' + policy.id + '/versions');
      versionCounts = { ...versionCounts, [policy.id]: versions.length };
      notify('已发布新版本');
    });
  }

  async function bind(path, value) {
    await run(async () => {
      await put(path + '/price-policy', { policy_id: value || null });
      await onCatalogChange();
      await tick();
      await load();
      if (policy) await loadDetail(policy);
      notify('绑定已更新');
    });
  }

  onMount(() => { void run(load); });
</script>

<div class="page-fill">
  <PageToolbar title="价格策略">
    {#snippet right()}
      {#if canWrite}
        <button disabled={busy} onclick={() => (creating = true)}><Plus size={15} /> 新建策略</button>
      {/if}
    {/snippet}
    {#snippet filters()}
      <QueryBar loading={busy} onSearch={() => {}} onReset={() => (keyword = '')}>
        <label>策略名称<input bind:value={keyword} placeholder="按名称筛选" /></label>
      </QueryBar>
    {/snippet}
  </PageToolbar>

  <div class="panel">
    <div class={['table-scroll', { 'table-busy': busy }]}>
      <table class="data-table">
        <thead><tr><th>策略名称</th><th>版本数</th><th>已绑定对象</th><th></th></tr></thead>
        <tbody>
          {#each paged as item (item.id)}
            <tr class="clickable" onclick={() => open(item)}>
              <td class="strong-cell">{item.name}</td>
              <td>{versionCounts[item.id] ?? '—'}</td>
              <td>
                {[
                  ...models.filter((m) => m.price_policy_id === item.id).map((m) => '采购 · ' + m.upstream_model),
                  ...aliases.filter((a) => a.price_policy_id === item.id).map((a) => '参考 · ' + a.name)
                ].join('、') || '未绑定'}
              </td>
              <td><button class="link-button" onclick={(e) => { e.stopPropagation(); void open(item); }}>查看</button></td>
            </tr>
          {:else}
            <tr class="empty-row"><td colspan="4"><div class="table-empty"><Inbox size={26} /><span>{busy ? '读取中…' : '暂无价格策略'}</span></div></td></tr>
          {/each}
        </tbody>
      </table>
    </div>
      <Pager page={page} pageSize={PAGE_SIZE} total={counted ? filtered.length : null}
        hasMore={page * PAGE_SIZE < filtered.length} onChange={(p) => { counted = true; page = p; }} />
  </div>
</div>

<Drawer open={!!policy} title={policy?.name ?? '价格策略'} onClose={() => (policy = null)}>
  {#if policy}
    <div class="drawer-body">
      {#each versions as version, index (version.version)}
        <details class="version" open={index === 0}>
          <summary>版本 {version.version} · {version.currency} · {version.timezone} · {dateTime(version.effective_at)}{index === 0 ? ' · 最新' : ''}</summary>
          <div class="table-scroll">
            <table class="data-table">
              <thead><tr><th>日期</th><th>时段</th>{#each prices as [, label]}<th>{label}</th>{/each}</tr></thead>
              <tbody>
                {#each version.periods as row}
                  <tr>
                    <td>{dayTypes[row.day_type] ?? row.day_type}</td>
                    <td>{minutesText(row.start_min)}–{minutesText(row.end_min)}</td>
                    {#each prices as [key]}<td>{row[key] ?? '—'}</td>{/each}
                  </tr>
                {/each}
              </tbody>
            </table>
          </div>
        </details>
      {:else}
        <div class="table-empty"><Inbox size={26} /><span>还没有发布过版本</span></div>
      {/each}

      {#if canWrite}
        <div class="publish">
          <h3>发布新版本</h3>
          <div class="form-grid">
            <label>币种<input bind:value={publishForm.currency} pattern="[A-Z]{3}" /></label>
            <label>时区<input bind:value={publishForm.timezone} /></label>
            <label>生效时间（留空立即生效）<input type="datetime-local" bind:value={publishForm.effective_at} /></label>
          </div>
          {#each periods as row, i}
            <div class="period-row">
              <label>日期
                <select bind:value={row.day_type}>
                  <option value="ALL">每天</option>
                  <option value="WORKDAY">工作日</option>
                  <option value="WEEKEND">周末</option>
                </select>
              </label>
              <label>开始<input type="number" min="0" max="1439" bind:value={row.start_min} /></label>
              <label>结束<input type="number" min="1" max="1440" bind:value={row.end_min} /></label>
              {#each prices as [key, label], j}
                <label>{label}<input inputmode="decimal" required={j < 2} bind:value={row[key]} /></label>
              {/each}
              <button class="ghost small" aria-label="移除时段" onclick={() => periods.splice(i, 1)}><Trash2 size={14} /></button>
            </div>
          {/each}
          <div class="actions-row">
            <button class="ghost" onclick={() => periods.push(period())}><Plus size={15} /> 添加时段</button>
            <button onclick={publish} disabled={busy || !periods.length}>发布新版本</button>
          </div>
        </div>
      {/if}

      <div class="publish">
        <h3>绑定对象</h3>
        {#each bindings as item (item.path)}
          <div class="bind-row">
            <span>{item.key}</span>
            {#if canWrite}
              <button class="link-button" disabled={busy} onclick={() => bind(item.path, '')}>解除绑定</button>
            {/if}
          </div>
        {:else}
          <div class="table-empty"><Inbox size={26} /><span>还没有对象绑定这个策略</span></div>
        {/each}
      </div>

      {#if canWrite}
        <div class="publish">
          <h3>绑定到对象</h3>
          <div class="form-grid">
            <label>渠道模型
              <select
                disabled={busy}
                value=""
                onchange={(e) => {
                  const value = e.currentTarget.value;
                  e.currentTarget.value = '';
                  if (value) bind('channel-models/' + value, policy.id);
                }}
              >
                <option value="">选择渠道模型</option>
                {#each models as m (m.id)}
                  <option value={m.id}>{(channels.find((c) => c.id === m.channel_id)?.name ?? '') + ' / ' + m.upstream_model}</option>
                {/each}
              </select>
            </label>
            <label>模型别名
              <select
                disabled={busy}
                value=""
                onchange={(e) => {
                  const value = e.currentTarget.value;
                  e.currentTarget.value = '';
                  if (value) bind('aliases/' + value, policy.id);
                }}
              >
                <option value="">选择别名</option>
                {#each aliases as a (a.id)}<option value={a.id}>{a.name}</option>{/each}
              </select>
            </label>
          </div>
        </div>
      {/if}
    </div>
  {/if}
</Drawer>

<Modal open={creating} title="新建价格策略" onClose={() => (creating = false)}>
  <div class="form-body">
    <label>策略名称<input bind:value={policyName} maxlength="100" placeholder="例如：深水航线采购价" /></label>
    <div class="form-actions">
      <button onclick={createPolicy} disabled={busy || !policyName.trim()}><Tags size={15} /> 创建</button>
    </div>
  </div>
</Modal>

<style>
  .clickable { cursor: pointer; }
  .strong-cell { font-weight: 650; color: var(--text); }
  .drawer-body { display: flex; flex-direction: column; gap: 16px; }
  .version { border: 1px solid var(--border-soft); border-radius: 10px; overflow: hidden; }
  .version summary { padding: 12px 14px; cursor: pointer; color: var(--text); font-size: 13px; background: var(--surface-subtle); }
  .version .data-table { min-width: 540px; }
  .version .data-table th, .version .data-table td { white-space: nowrap; padding: 0 12px; }
  .publish { display: flex; flex-direction: column; gap: 12px; padding-top: 14px; border-top: 1px solid var(--border-soft); }
  .publish h3 { margin: 0; font-size: 14px; }
  .form-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(180px, 1fr)); gap: 12px; }
  .form-grid label, .period-row label { display: flex; flex-direction: column; gap: 6px; color: var(--text-secondary); font-size: 12px; font-weight: 550; }
  .period-row { display: flex; flex-wrap: wrap; align-items: flex-end; gap: 10px; padding: 12px; border: 1px solid var(--border-soft); border-radius: 10px; background: var(--surface-subtle); }
  .period-row input[type=number] { width: 6.5rem; }
  .actions-row { display: flex; flex-wrap: wrap; gap: 10px; }
  .bind-row { display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 8px 0; border-bottom: 1px solid var(--border-soft); font-size: 13px; }
  .form-body { display: flex; flex-direction: column; gap: 16px; padding: 4px 0 0; }
  .form-body label { display: flex; flex-direction: column; gap: 7px; color: var(--text-secondary); font-size: 12px; font-weight: 550; }
  .form-actions { display: flex; justify-content: flex-end; gap: 10px; }
  .ghost.small { width: 30px; height: 30px; padding: 0; }
</style>
