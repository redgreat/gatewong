<script>
  import { onMount } from 'svelte';
  import { RefreshCw, Download } from '@lucide/svelte';

  let { api, aliases } = $props();
  const params = new URLSearchParams(location.search);
  const today = new Intl.DateTimeFormat('sv-SE', {timeZone:'Asia/Shanghai'}).format(new Date());
  const groups = { channel:'渠道', user:'用户', key:'访问密钥', alias:'模型别名', date:'日期' };
  const states = { completed:'成功', interrupted:'中断', failed:'失败', running:'处理中' };
  const size = 10;
  let date = $state(params.get('date') || today);
  let to = $state(params.get('to') || '');
  let alias = $state(params.get('alias_id') || '');
  let status = $state(params.get('status') || '');
  let id = $state(params.get('request_id') || '');
  let group = $state(params.get('group_by') || 'channel');
  let tab = $state(params.get('tab') === 'requests' ? 'requests' : 'costs');
  let page = $state(Number(params.get('page')) || 1);
  let overview = $state(null);
  let rows = $state(null);
  let detail = $state(null);
  let drawer;
  let busy = $state(false);
  let error = $state('');
  let activeGroup = $state('');
  let query = '';

  async function run(task) {
    if (busy) return;
    busy = true;
    error = '';
    try { await task(); }
    catch (e) { error = e.message; }
    finally { busy = false; }
  }

  function load(next = 1, view = tab) {
    return run(async () => {
      if (to && (to < date || Date.parse(to)-Date.parse(date) >= 31*86400000))
        throw new Error('请选择连续的 1 至 31 天。');
      const q = new URLSearchParams({date});
      for (const [key,value] of Object.entries({to,alias_id:alias,status,request_id:id.trim()}))
        if (value) q.set(key,value);
      const path = view === 'requests' ? 'requests?' : 'costs/summary?group_by=' + encodeURIComponent(group) + '&';
      const [summary, result] = await Promise.all([
        api('overview?' + q), api(path + q + '&page_size=' + size + '&page=' + next)
      ]);
      overview = summary;
      rows = result;
      tab = view;
      page = next;
      activeGroup = group;
      query = q.toString();
      history.replaceState(null,'','?' + new URLSearchParams({...Object.fromEntries(q),tab,page,group_by:group}));
    });
  }

  export function reload() {
    return load(page);
  }

  function inspect(request) {
    void run(async () => {
      detail = await api('requests/' + request);
      drawer.showModal();
    });
  }

  function download() {
    void run(async () => {
      const lines = [];
      let n = 1;
      while (true) {
        const batch = await api('costs/summary?' + query + '&group_by=' + encodeURIComponent(activeGroup) + '&page_size=200&page=' + n);
        for (const {label,group_id,...data} of batch.items) {
          const value = activeGroup === 'date' ? group_id : '…' + group_id.slice(-8);
          lines.push(JSON.stringify({[activeGroup]:value,...data}));
        }
        if (n++ * 200 >= batch.total) break;
      }
      const link = document.createElement('a');
      link.href = URL.createObjectURL(new Blob([lines.join('\n')+'\n'], {type:'application/x-ndjson'}));
      link.download = 'costs-' + overview.date + '.jsonl';
      link.click();
      setTimeout(() => URL.revokeObjectURL(link.href),1000);
    });
  }

  onMount(() => { void load(page); });
</script>

<section id="operations" aria-busy={busy}>
  <h2>运营概览</h2>
  <fieldset disabled={busy}>
    <form onsubmit={e => {e.preventDefault(); void load();}}>
      <label>起始日 · 上海时间<input type="date" required bind:value={date}></label>
      <label>结束日（默认同日）<input type="date" min={date} bind:value={to}></label>
      <label>模型别名<select bind:value={alias}><option value="">全部</option>
        {#each aliases as a}<option value={a.id}>{a.name}</option>{/each}
      </select></label>
      <label>请求状态<select bind:value={status}><option value="">全部</option>
        {#each Object.entries(states) as [value,name]}<option {value}>{name}</option>{/each}
      </select></label>
      <label>请求 ID<input bind:value={id} placeholder="精确查询" pattern="[a-f0-9]{32}"></label>
      <button><RefreshCw size={15}/> 查询</button>
    </form>
    {#if error}<p role="alert">{error}</p>{/if}
    {#if overview}
      <small>{overview.date} 至 {overview.end_date} · 最长 31 天</small>
      <div class="cards">
        <div>请求 / 尝试<strong>{overview.request_count} / {overview.attempt_count}</strong></div>
        <div>成功率<strong>{overview.success_rate == null ? '—' : overview.success_rate + '%'}</strong></div>
        <div>首字 P95 · {overview.first_content_samples} 条<strong>{overview.first_content_p95_ms == null ? '—' : overview.first_content_p95_ms + ' ms'}</strong></div>
        <div>已知 Token<strong>{overview.total_tokens?.toLocaleString() ?? '—'}</strong></div>
        <div>待核对尝试<strong>{overview.pending_count}</strong></div>
      </div>
      {#if overview.missing_usage_count}<p>{overview.missing_usage_count} 次尝试缺少完整 Token 数。</p>{/if}
      {#each overview.costs as c}
        <p><b>{c.currency ?? '币种未知'}</b>　已确认 {c.confirmed_amount ?? '—'}　待核对已知金额 {c.pending_amount ?? '—'}　金额未知 {c.unknown_count} 笔</p>
      {/each}
      <nav>
        <button aria-pressed={tab==='costs'} onclick={() => load(1,'costs')}>费用统计</button>
        <button aria-pressed={tab==='requests'} onclick={() => load(1,'requests')}>调用日志</button>
        {#if tab==='costs'}
          <select aria-label="费用分组" bind:value={group} onchange={e => {group=e.currentTarget.value; void load();}}>
            {#each Object.entries(groups) as [value,name]}<option {value}>按{name}</option>{/each}
          </select>
          <button disabled={!rows.total} onclick={download}><Download size={15}/> 脱敏导出</button>
        {/if}
      </nav>
      <div class="scroll">
        {#if tab==='costs'}
          <table>
            <thead><tr><th>{groups[activeGroup]}</th><th>币种</th><th>请求 / 尝试</th><th>Token</th><th>已确认</th><th>待核对金额</th><th>未知笔数</th><th>已冲正</th></tr></thead>
            <tbody>{#each rows.items as r}
              <tr><td title={r.group_id}>{r.label}{activeGroup==='key' ? ' …'+r.group_id.slice(-8) : ''}</td><td>{r.currency ?? '未知'}</td><td>{r.request_count} / {r.attempt_count}</td><td>{r.total_tokens ?? '—'}</td><td>{r.confirmed_amount ?? '—'}</td><td>{r.pending_amount ?? '—'}</td><td>{r.unknown_count}</td><td>{r.corrected_count}</td></tr>
            {/each}</tbody>
          </table>
        {:else}
          <table>
            <thead><tr><th>请求 ID · 查看详情</th><th>开始时间（上海）</th><th>别名</th><th>状态</th><th>尝试</th><th>首字 ms</th><th>Token</th><th>待核对</th></tr></thead>
            <tbody>{#each rows.items as r}
              <tr><td><button onclick={() => inspect(r.request_id)}>{r.request_id}</button></td><td>{new Date(r.started_at).toLocaleString('zh-CN',{timeZone:'Asia/Shanghai'})}</td><td>{r.alias_name}</td><td>{states[r.status] ?? r.status}</td><td>{r.attempt_count}</td><td>{r.first_content_ms ?? '—'}</td><td>{r.total_tokens ?? '—'}</td><td>{r.pending_count}</td></tr>
            {/each}</tbody>
          </table>
        {/if}
      </div>
      <nav>共 {rows.total} 条 · 第 {page} 页
        <button disabled={page<=1} onclick={() => load(page-1)}>上一页</button>
        <button disabled={page*size>=rows.total} onclick={() => load(page+1)}>下一页</button>
      </nav>
    {/if}
  </fieldset>
</section>

<dialog bind:this={drawer} aria-label="请求详情">
  <button onclick={() => drawer.close()}>关闭</button>
  {#if detail}
    <h3>{detail.alias_name} · 修订 {detail.revision}</h3>
    <p>{detail.request_id} · {detail.project} · {detail.owner_id}</p>
    {#each detail.attempts as a}
      <h4>尝试 {a.seq} · {a.channel_name} / {a.upstream_model}</h4>
      <p>{states[a.status] ?? a.status} {a.failure_reason ?? ''} · 首字 {a.first_content_ms ?? '—'} ms</p>
      <p>用量来源 {a.usage_source ?? '未知'} · 输入 {a.usage?.prompt_tokens ?? '—'} · 输出 {a.usage?.completion_tokens ?? '—'}</p>
      <p>{a.cost_status} · 采购 {a.confirmed_amount ?? a.pending_amount ?? '未知'} {a.currency ?? ''}</p>
      {#each a.costs ?? [] as c}
        <details><summary>{c.kind==='purchase' ? '原始采购' : '参考价'} · {c.amount ?? '未知'} {c.currency ?? ''} · {c.status}</summary>
          <pre>{JSON.stringify({price:c.price,items:c.items,usage:c.usage},null,2)}</pre>
        </details>
      {/each}
    {/each}
  {/if}
</dialog>

<style>
  section {max-width: 1100px; margin-bottom: 28px}
  fieldset,dialog {min-width:0; background:white; padding:18px; border:1px solid #e2e8f0; border-radius:12px}
  form,nav {display:flex;flex-wrap:wrap;gap:10px;align-items:end;margin:10px 0}
  nav {align-items:center;margin-top:20px}
  label {display:grid;gap:5px}
  input,select,button {padding:7px;border:1px solid #cbd5e1;border-radius:6px;font:inherit}
  button {display:inline-flex;gap:5px;align-items:center;background:#eff6ff;color:#1d4ed8;cursor:pointer}
  button[aria-pressed=true],form button {background:#2563eb;color:white}
  button:disabled {opacity:.5}
  .cards {display:grid;grid-template-columns:repeat(auto-fit,minmax(140px,1fr));gap:10px;margin:15px 0}
  .cards div {background:#f5f7fb;padding:14px;border-radius:8px;color:#475569}
  strong {display:block;font-size:1.4rem;color:#1e293b;margin-top:6px}
  .scroll {overflow:auto}
  table {width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}
  td,th {text-align:left;white-space:nowrap;padding:10px;border-bottom:1px solid #e2e8f0}
  th {background:#f5f7fb}
  dialog {margin:0 0 0 auto;width:min(500px,90vw);height:100%;max-height:100%;overflow-wrap:anywhere}
  dialog::backdrop {background:#0f172a55}
  pre {white-space:pre-wrap}
  [role=alert] {color:#991b1b}
</style>
