<script>
  import { onMount } from 'svelte';
  import { Plus, Tags, Trash2 } from '@lucide/svelte';
  import { get, post, put } from '../api.js';
  import { dateTime } from '../api.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import EmptyState from '../components/EmptyState.svelte';

  // 价格策略：按时段发布版本，再把采购策略绑到渠道模型、参考策略绑到别名。
  const prices = [
    ['input_price', '输入'],
    ['output_price', '输出'],
    ['cache_read_price', '缓存读'],
    ['cache_write_price', '缓存写'],
    ['reasoning_price', '推理']
  ];

  let { canWrite = false, channels = [], models = [], aliases = [], onCatalogChange = () => {} } = $props();

  let policies = $state([]);
  let versions = $state([]);
  let policy = $state('');
  let busy = $state(false);
  let error = $state('');
  let feedback = $state('');
  let creating = $state(false);
  let policyName = $state('');
  let periods = $state([period()]);
  let publishForm = $state({ currency: 'CNY', timezone: 'Asia/Shanghai', effective_at: '' });

  function period() {
    return { day_type: 'ALL', start_min: 0, end_min: 1440, input_price: '', output_price: '' };
  }

  async function run(task) {
    if (busy) return;
    busy = true;
    error = '';
    feedback = '';
    try {
      await task();
    } catch (failure) {
      error = failure.message;
    } finally {
      busy = false;
    }
  }

  async function load() {
    await run(async () => {
      policies = await get('price-policies');
      await history();
    });
  }

  async function history() {
    versions = policy ? await get('price-policies/' + policy + '/versions') : [];
  }

  async function createPolicy() {
    if (!policyName.trim()) return;
    await run(async () => {
      const item = await post('price-policies', { name: policyName.trim() });
      policy = item.id;
      policyName = '';
      creating = false;
      await load();
      feedback = '策略已创建';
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
      await post('price-policies/' + policy + '/versions', data);
      await history();
      feedback = '已发布新版本';
    });
  }

  async function bindPolicy(path, value) {
    await run(async () => {
      await put(path + '/price-policy', { policy_id: value || null });
      await onCatalogChange();
      feedback = '绑定已更新';
    });
  }

  onMount(() => { void load(); });
</script>

<div class="page-fill">
  <PageToolbar title="价格策略" subtitle="单价按每百万 Token 填写，每个日期组须连续覆盖 0 到 1440 分钟。">
    {#snippet right()}
      {#if canWrite}
        <button onclick={() => { creating = true; error = ''; }}><Plus size={15} /> 新建策略</button>
      {/if}
    {/snippet}
  </PageToolbar>

  {#if error}<div class="panel"><div class="page-pad"><EmptyState kind="error" text={error} /></div></div>{/if}
  {#if feedback}<div class="panel"><div class="page-pad"><p class="status-link success">{feedback}</p></div></div>{/if}

  <div class="panel">
    <div class="page-pad">
      <label class="selector">查看策略
        <select value={policy} onchange={(e) => { policy = e.currentTarget.value; void run(history); }}>
          <option value="">请选择策略</option>
          {#each policies as item (item.id)}<option value={item.id}>{item.name}</option>{/each}
        </select>
      </label>

      {#each versions as version (version.version)}
        <details class="version">
          <summary>
            版本 {version.version} · {version.currency} · {version.timezone} · {dateTime(version.effective_at)}
          </summary>
          <div class="table-scroll">
            <table class="data-table">
              <thead><tr><th>日期类型</th><th>时段（分钟）</th>{#each prices as [, label]}<th>{label}</th>{/each}</tr></thead>
              <tbody>
                {#each version.periods as row}
                  <tr>
                    <td>{row.day_type}</td>
                    <td>{row.start_min}–{row.end_min}</td>
                    {#each prices as [key]}<td>{row[key] ?? '—'}</td>{/each}
                  </tr>
                {/each}
              </tbody>
            </table>
          </div>
        </details>
      {/each}

      {#if canWrite && policy}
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
    </div>
  </div>
</div>

<div class="page-fill">
  <PageToolbar title="策略绑定" subtitle="采购价绑到渠道模型（每次尝试计费），参考价绑到别名（每请求最多一次）。" />
  <div class="panel">
    <div class="table-scroll">
      <table class="data-table">
        <thead><tr><th>对象</th><th>类型</th><th>当前策略</th></tr></thead>
        <tbody>
          {#each models as item (item.id)}
            <tr>
              <td>{(channels.find((c) => c.id === item.channel_id)?.name ?? '') + ' / ' + item.upstream_model}</td>
              <td><span class="pill">采购</span></td>
              <td>
                <select
                  disabled={!canWrite}
                  value={item.price_policy_id ?? ''}
                  onchange={(e) => bindPolicy('channel-models/' + item.id, e.currentTarget.value)}
                >
                  <option value="">未绑定</option>
                  {#each policies as option (option.id)}<option value={option.id}>{option.name}</option>{/each}
                </select>
              </td>
            </tr>
          {/each}
          {#each aliases as item (item.id)}
            <tr>
              <td>{item.name}</td>
              <td><span class="pill">参考</span></td>
              <td>
                <select
                  disabled={!canWrite}
                  value={item.price_policy_id ?? ''}
                  onchange={(e) => bindPolicy('aliases/' + item.id, e.currentTarget.value)}
                >
                  <option value="">未绑定</option>
                  {#each policies as option (option.id)}<option value={option.id}>{option.name}</option>{/each}
                </select>
              </td>
            </tr>
          {/each}
          {#if !models.length && !aliases.length}
            <tr class="empty-row"><td colspan="3">暂无可绑定的渠道模型或别名</td></tr>
          {/if}
        </tbody>
      </table>
    </div>
  </div>
</div>

{#if creating}
  <div class="modal-layer" role="dialog" aria-modal="true" aria-label="新建策略">
    <div class="modal">
      <div class="modal-header">
        <h2>新建价格策略</h2>
        <button class="icon-button" aria-label="关闭" onclick={() => (creating = false)}>×</button>
      </div>
      <div class="form-body">
        <label>策略名称<input bind:value={policyName} maxlength="100" placeholder="例如：深水航线采购价" /></label>
        <div class="form-actions">
          <button onclick={createPolicy} disabled={busy || !policyName.trim()}><Tags size={15} /> 创建</button>
        </div>
      </div>
    </div>
  </div>
{/if}

<style>
  .page-pad { padding: 16px 24px; display: flex; flex-direction: column; gap: 16px; }
  .selector { display: flex; flex-direction: column; gap: 7px; color: var(--text-secondary); font-size: 12px; max-width: 320px; }
  .version { border: 1px solid var(--border-soft); border-radius: 10px; overflow: hidden; }
  .version summary { padding: 12px 16px; cursor: pointer; color: var(--text); font-size: 13px; background: var(--surface-subtle); }
  .publish { display: flex; flex-direction: column; gap: 14px; padding-top: 8px; border-top: 1px solid var(--border-soft); }
  .publish h3 { margin: 0; font-size: 14px; }
  .form-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(200px, 1fr)); gap: 14px; }
  .form-grid label, .period-row label { display: flex; flex-direction: column; gap: 7px; color: var(--text-secondary); font-size: 12px; font-weight: 550; }
  .period-row { display: flex; flex-wrap: wrap; align-items: flex-end; gap: 10px; padding: 12px; border: 1px solid var(--border-soft); border-radius: 10px; background: var(--surface-subtle); }
  .period-row input[type=number] { width: 7rem; }
  .actions-row { display: flex; flex-wrap: wrap; gap: 10px; }
  .form-body { display: flex; flex-direction: column; gap: 16px; padding: 18px 20px 20px; }
  .form-body label { display: flex; flex-direction: column; gap: 7px; color: var(--text-secondary); font-size: 12px; font-weight: 550; }
  .form-actions { display: flex; justify-content: flex-end; gap: 10px; }
  .ghost.small { width: 30px; height: 30px; padding: 0; }
</style>
