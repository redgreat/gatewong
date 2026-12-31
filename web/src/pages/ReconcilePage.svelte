<script>
  import { onMount } from 'svelte';
  import { CheckCircle2, RefreshCw, Inbox } from '@lucide/svelte';
  import { get, post, money, tokens, dateTime } from '../api.js';
  import { notify } from '../toast.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import QueryBar from '../components/QueryBar.svelte';
  import Pager from '../components/Pager.svelte';

  // 账单对账：按上游账单确认采购金额，系统据此释放或调整预算预留。
  let { canWrite = false, models = [] } = $props();

  let reviews = $state([]);
  let costs = $state([]);
  let busy = $state(false);
  let forms = $state({});
  let keyword = $state('');
  let tab = $state('reviews');

  let filtered = $derived(
    keyword.trim() ? reviews.filter((item) => item.request_id === keyword.trim()) : reviews
  );
  let filteredCosts = $derived(
    keyword.trim() ? costs.filter((item) => item.request_id === keyword.trim()) : costs
  );

  const PAGE_SIZE = 10;
  let page = $state(1);
  let costPage = $state(1);
  let counted = $state(false);
  let costCounted = $state(false);
  $effect(() => { keyword; page = 1; costPage = 1; counted = false; costCounted = false; });
  let paged = $derived(filtered.slice((page - 1) * PAGE_SIZE, page * PAGE_SIZE));
  let pagedCosts = $derived(filteredCosts.slice((costPage - 1) * PAGE_SIZE, costPage * PAGE_SIZE));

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
    await run(async () => {
      [reviews, costs] = await Promise.all([get('reconciliation'), get('costs')]);
    });
  }

  function modelName(id) {
    return models.find((model) => model.id === id)?.upstream_model ?? id;
  }

  function field(item, key, value) {
    forms = { ...forms, [item.request_id + '/' + item.seq]: { ...(forms[item.request_id + '/' + item.seq] ?? {}), [key]: value } };
  }

  async function reconcile(item) {
    const key = item.request_id + '/' + item.seq;
    const data = forms[key] ?? {};
    if (!data.amount || !data.evidence) {
      notify('请填写账单金额与上游账单编号。', 'error');
      return;
    }
    if (!confirm('按上游账单确认采购金额 ' + data.amount + ' ' + (data.currency || item.currency || '') + ' 并调整预算？提交后无法覆盖。')) return;
    await run(async () => {
      await post('requests/' + item.request_id + '/reconcile', {
        seq: item.seq,
        currency: data.currency || item.currency,
        amount: data.amount,
        evidence: data.evidence
      });
      await load();
      const next = { ...forms };
      delete next[key];
      forms = next;
      notify('已确认 ' + item.request_id + ' 尝试 ' + item.seq);
    });
  }

  onMount(() => { void load(); });
</script>

<div class="page-fill">
  <PageToolbar title="账单对账">
    {#snippet right()}
      <button class="ghost" onclick={load} disabled={busy}><RefreshCw size={15} /> 刷新</button>
    {/snippet}
    {#snippet filters()}
      <div class="tabs">
        <button class:active={tab === 'reviews'} onclick={() => (tab = 'reviews')}>待核对</button>
        <button class:active={tab === 'costs'} onclick={() => (tab = 'costs')}>费用明细</button>
      </div>
      <QueryBar loading={busy} onSearch={load} onReset={() => { keyword = ''; void load(); }}>
        <label>请求 ID<input bind:value={keyword} placeholder="精确筛选" /></label>
      </QueryBar>
    {/snippet}
  </PageToolbar>

  <div class="panel">
    <div class="table-scroll" class:table-busy={busy}>
      {#if tab === 'reviews'}
        <table class="data-table">
          <thead><tr><th>请求</th><th>尝试</th><th>渠道模型</th><th>状态</th><th>原金额</th><th>确认金额</th><th>凭据</th></tr></thead>
          <tbody>
            {#each paged as item (item.request_id + '/' + item.seq)}
              <tr>
                <td>{item.request_id}</td>
                <td>{item.seq}</td>
                <td>{modelName(item.channel_model_id)}</td>
                <td>
                  <span class="status-link" class:success={item.confirmed_amount !== null} class:danger={item.confirmed_amount === null}>
                    {item.confirmed_amount !== null ? '已核对' : '待核对'}
                  </span>
                </td>
                <td>{money(item.original_amount, item.currency)}</td>
                <td>{money(item.confirmed_amount, item.confirmed_currency ?? item.currency)}</td>
                <td>{item.evidence ?? '—'}</td>
              </tr>
              {#if item.confirmed_amount === null && canWrite}
                <tr class="form-row">
                  <td colspan="7">
                    <div class="reconcile-form">
                      <label>币种<input
                        value={forms[item.request_id + '/' + item.seq]?.currency ?? item.currency ?? ''}
                        readonly={!!item.currency}
                        pattern="[A-Z]{3}"
                        oninput={(e) => field(item, 'currency', e.currentTarget.value)} /></label>
                      <label>账单金额<input
                        value={forms[item.request_id + '/' + item.seq]?.amount ?? ''}
                        inputmode="decimal"
                        placeholder="0.00000000"
                        oninput={(e) => field(item, 'amount', e.currentTarget.value)} /></label>
                      <label>上游账单编号<input
                        value={forms[item.request_id + '/' + item.seq]?.evidence ?? ''}
                        maxlength="100"
                        placeholder="statement-123"
                        oninput={(e) => field(item, 'evidence', e.currentTarget.value)} /></label>
                      <button onclick={() => reconcile(item)} disabled={busy}><CheckCircle2 size={15} /> 确认并修复预算</button>
                    </div>
                  </td>
                </tr>
              {/if}
            {:else}
              <tr class="empty-row"><td colspan="7"><div class="table-empty"><Inbox size={26} /><span>{busy ? '读取中…' : '暂无核对记录'}</span></div></td></tr>
            {/each}
          </tbody>
        </table>
        <Pager page={page} pageSize={PAGE_SIZE} total={counted ? filtered.length : null}
          hasMore={page * PAGE_SIZE < filtered.length} onChange={(p) => { counted = true; page = p; }} />
      {:else}
        <table class="data-table">
          <thead><tr><th>请求</th><th>尝试</th><th>类型</th><th>金额</th><th>状态</th><th>Token</th><th>开始时间</th></tr></thead>
          <tbody>
            {#each pagedCosts as cost (cost.request_id + '/' + cost.seq + '/' + cost.kind)}
              <tr>
                <td>{cost.request_id}</td>
                <td>{cost.seq}</td>
                <td><span class="pill">{cost.kind === 'purchase' ? '采购' : '参考'}</span></td>
                <td>{money(cost.confirmed_amount ?? cost.amount, cost.confirmed_currency ?? cost.currency)}</td>
                <td>{cost.confirmed_amount != null ? '已核对' : cost.status}</td>
                <td>{tokens(cost.usage?.total_tokens)}</td>
                <td>{dateTime(cost.started_at)}</td>
              </tr>
            {:else}
              <tr class="empty-row"><td colspan="7"><div class="table-empty"><Inbox size={26} /><span>{busy ? '读取中…' : '暂无费用记录'}</span></div></td></tr>
            {/each}
          </tbody>
        </table>
        <Pager page={costPage} pageSize={PAGE_SIZE} total={costCounted ? filteredCosts.length : null}
          hasMore={costPage * PAGE_SIZE < filteredCosts.length} onChange={(p) => { costCounted = true; costPage = p; }} />
      {/if}
    </div>
  </div>
</div>

<style>
  .page-pad { padding: 16px 24px; }
  .form-row td { background: var(--surface-subtle); padding: 0; }
  .reconcile-form { display: flex; flex-wrap: wrap; align-items: flex-end; gap: 12px; padding: 14px 18px; }
  .reconcile-form label { display: flex; flex-direction: column; gap: 6px; color: var(--text-secondary); font-size: 12px; }
  .reconcile-form input { width: 10rem; }
</style>
