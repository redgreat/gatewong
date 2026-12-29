<script>
  import { onMount } from 'svelte';
  import { Download } from '@lucide/svelte';
  import { get } from '../api.js';
  import { money, tokens, dateTime } from '../api.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import QueryBar from '../components/QueryBar.svelte';
  import Pager from '../components/Pager.svelte';
  import EmptyState from '../components/EmptyState.svelte';
  import Drawer from '../components/Drawer.svelte';

  // 调用日志：按请求分页查看，可展开每次尝试的线路、用量与费用明细；
  // 费用统计按渠道、用户、密钥、别名或日期分组，并支持脱敏导出。
  const today = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Asia/Shanghai' }).format(new Date());
  const groups = { channel: '渠道', user: '用户', key: '访问密钥', alias: '模型别名', date: '日期' };
  const states = { completed: '成功', interrupted: '中断', failed: '失败', running: '处理中' };
  const size = 10;

  let { aliases = [] } = $props();

  let date = $state(today);
  let to = $state('');
  let alias = $state('');
  let status = $state('');
  let id = $state('');
  let group = $state('channel');
  let tab = $state('costs');
  let page = $state(1);
  let rows = $state(null);
  let total = $state(null);
  let overview = $state(null);
  let detail = $state(null);
  let detailOpen = $state(false);
  let busy = $state(false);
  let error = $state('');
  let activeGroup = $state('channel');
  let query = $state('');

  // 首次加载不查总数；用户翻到第二页起才补查，避免每次都付 count 的代价。
  async function load(next = 1, view = tab) {
    if (busy) return;
    busy = true;
    error = '';
    try {
      if (to && (to < date || Date.parse(to) - Date.parse(date) >= 31 * 86400000)) {
        throw new Error('请选择连续的 1 至 31 天。');
      }
      const q = new URLSearchParams({ date });
      for (const [key, value] of Object.entries({ to, alias_id: alias, status, request_id: id.trim() })) {
        if (value) q.set(key, value);
      }
      const path = view === 'requests'
        ? 'requests?'
        : 'costs/summary?group_by=' + encodeURIComponent(group) + '&';
      const countPath = view === 'requests'
        ? 'requests/count?'
        : 'costs/count?group_by=' + encodeURIComponent(group) + '&';
      const result = await get(path + q + '&page_size=' + size + '&page=' + next);
      rows = result;
      tab = view;
      page = next;
      activeGroup = group;
      query = q.toString();
      if (next > 1 && total === null) {
        const counted = await get(countPath + q);
        total = counted?.count ?? null;
      }
      if (total !== null && next * size >= total) total = Math.max(total, next * size);
    } catch (e) {
      error = e.message;
      rows = null;
    } finally {
      busy = false;
    }
  }

  // 换筛选条件时总数失效，重新懒查。
  function reload() {
    total = null;
    return load(1);
  }

  async function inspect(requestId) {
    try {
      detail = await get('requests/' + requestId);
      detailOpen = true;
    } catch (e) {
      error = e.message;
    }
  }

  async function download() {
    if (busy) return;
    busy = true;
    error = '';
    try {
      const lines = [];
      let n = 1;
      while (true) {
        const batch = await get('costs/summary?' + query + '&group_by=' + encodeURIComponent(activeGroup)
          + '&page_size=200&page=' + n);
        for (const { label, group_id, ...data } of batch.items) {
          const value = activeGroup === 'date' ? group_id : '…' + group_id.slice(-8);
          lines.push(JSON.stringify({ [activeGroup]: value, ...data }));
        }
        if (n++ * 200 >= batch.total) break;
      }
      const link = document.createElement('a');
      link.href = URL.createObjectURL(new Blob([lines.join('\n') + '\n'], { type: 'application/x-ndjson' }));
      link.download = 'costs-' + (overview?.date ?? today) + '.jsonl';
      link.click();
      setTimeout(() => URL.revokeObjectURL(link.href), 1000);
    } catch (e) {
      error = e.message;
    } finally {
      busy = false;
    }
  }

  onMount(() => { void load(1); });
</script>

<div class="page-fill">
  <PageToolbar title="调用日志" subtitle="按请求查看尝试明细，按维度汇总采购成本。">
    {#snippet filters()}
      <QueryBar loading={busy} onSearch={reload} onReset={() => { date = today; to = ''; alias = ''; status = ''; id = ''; total = null; void load(1); }}>
        <label>起始日<input type="date" bind:value={date} /></label>
        <label>结束日<input type="date" min={date} bind:value={to} /></label>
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
        <label>请求 ID<input bind:value={id} placeholder="精确查询" /></label>
      </QueryBar>
    {/snippet}
  </PageToolbar>

  <div class="panel">
    <div class="tabs">
      <button class:active={tab === 'costs'} onclick={() => { total = null; void load(1, 'costs'); }}>费用统计</button>
      <button class:active={tab === 'requests'} onclick={() => { total = null; void load(1, 'requests'); }}>调用日志</button>
      {#if tab === 'costs'}
        <select aria-label="费用分组" bind:value={group} onchange={() => { total = null; void load(1); }}>
          {#each Object.entries(groups) as [value, name]}<option {value}>按{name}</option>{/each}
        </select>
        <button class="ghost" disabled={!rows?.total} onclick={download}><Download size={15} /> 脱敏导出</button>
      {/if}
    </div>

    {#if error}
      <div class="page-pad"><EmptyState kind="error" text={error} /></div>
    {:else if rows && rows.items?.length}
      <div class="table-scroll" class:table-busy={busy}>
        {#if tab === 'costs'}
          <table class="data-table">
            <thead>
              <tr><th>{groups[activeGroup]}</th><th>币种</th><th>请求 / 尝试</th><th>Token</th><th>已确认</th><th>待核对金额</th><th>未知笔数</th><th>已冲正</th></tr>
            </thead>
            <tbody>
              {#each rows.items as r}
                <tr>
                  <td title={r.group_id}>
                    {r.label}{activeGroup === 'key' ? ' …' + r.group_id.slice(-8) : ''}
                  </td>
                  <td>{r.currency ?? '未知'}</td>
                  <td>{r.request_count} / {r.attempt_count}</td>
                  <td>{tokens(r.total_tokens)}</td>
                  <td>{money(r.confirmed_amount, r.currency)}</td>
                  <td>{money(r.pending_amount, r.currency)}</td>
                  <td>{r.unknown_count}</td>
                  <td>{r.corrected_count}</td>
                </tr>
              {/each}
            </tbody>
          </table>
        {:else}
          <table class="data-table">
            <thead>
              <tr><th>请求 ID</th><th>开始时间</th><th>别名</th><th>状态</th><th>尝试</th><th>首字 ms</th><th>Token</th><th>待核对</th></tr>
            </thead>
            <tbody>
              {#each rows.items as r}
                <tr>
                  <td><button class="link-button" onclick={() => inspect(r.request_id)}>{r.request_id}</button></td>
                  <td>{dateTime(r.started_at)}</td>
                  <td>{r.alias_name}</td>
                  <td><span class="status-link" class:success={r.status === 'completed'} class:danger={r.status === 'failed'}>{states[r.status] ?? r.status}</span></td>
                  <td>{r.attempt_count}</td>
                  <td>{r.first_content_ms ?? '—'}</td>
                  <td>{tokens(r.total_tokens)}</td>
                  <td>{r.pending_count}</td>
                </tr>
              {/each}
            </tbody>
          </table>
        {/if}
      </div>
      <Pager page={page} pageSize={size} {total} hasMore={rows.items.length === size} onChange={(p) => load(p)} />
    {:else if !busy}
      <div class="page-pad"><EmptyState text="没有符合条件的记录" /></div>
    {/if}
  </div>
</div>

<Drawer open={detailOpen} title="请求详情" onClose={() => (detailOpen = false)}>
  {#if detail}
    <div class="detail-body">
      <p class="record-count">{detail.request_id} · {detail.project} · {detail.owner_id}</p>
      <p class="record-count">{detail.alias_name} · 修订 {detail.revision}</p>
      {#each detail.attempts as a}
        <div class="attempt">
          <h3>尝试 {a.seq} · {a.channel_name} / {a.upstream_model}</h3>
          <p>{states[a.status] ?? a.status} {a.failure_reason ?? ''} · 首字 {a.first_content_ms ?? '—'} ms</p>
          <p>用量来源 {a.usage_source ?? '未知'} · 输入 {a.usage?.prompt_tokens ?? '—'} · 输出 {a.usage?.completion_tokens ?? '—'}</p>
          <p>{a.cost_status} · 采购 {money(a.confirmed_amount ?? a.pending_amount, a.currency)}</p>
          {#each a.costs ?? [] as c}
            <details>
              <summary>{c.kind === 'purchase' ? '原始采购' : '参考价'} · {money(c.amount, c.currency)} · {c.status}</summary>
              <pre>{JSON.stringify({ price: c.price, items: c.items, usage: c.usage }, null, 2)}</pre>
            </details>
          {/each}
        </div>
      {/each}
    </div>
  {/if}
</Drawer>

<style>
  .tabs { display: flex; align-items: center; gap: 10px; padding: 14px 24px; border-bottom: 1px solid var(--border-soft); }
  .tabs button.active { color: var(--primary); border-color: var(--primary); }
  .page-pad { padding: 16px 24px; }
  .detail-body { display: flex; flex-direction: column; gap: 14px; padding: 16px 18px; max-height: 60vh; overflow-y: auto; }
  .attempt { padding: 14px; border: 1px solid var(--border-soft); border-radius: 10px; background: var(--surface-subtle); }
  .attempt h3 { margin: 0 0 8px; font-size: 14px; }
  .attempt p { margin: 4px 0; color: var(--text-secondary); font-size: 13px; }
  pre { white-space: pre-wrap; font-size: 12px; color: var(--text-secondary); }
</style>
