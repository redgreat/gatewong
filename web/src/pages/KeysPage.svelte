<script>
  import { onMount } from 'svelte';
  import { Plus, Pencil, RotateCw, Ban, X, Inbox, SlidersHorizontal, Copy } from '@lucide/svelte';
  import { get, post, put, dateTime } from '../api.js';
  import { notify } from '../toast.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import QueryBar from '../components/QueryBar.svelte';
  import Pager from '../components/Pager.svelte';
  import Modal from '../components/Modal.svelte';
  import KeyLimits from '../components/KeyLimits.svelte';

  // 访问密钥：面向 eadm 用户签发 gw_ 密钥，限定可用别名，并支持轮换与撤销。
  let { aliases = [], canWrite = false } = $props();

  let keys = $state([]);
  let users = $state([]);
  let query = $state('');
  let busy = $state(false);
  let plaintext = $state('');
  let editing = $state(null);
  let selected = $state([]);
  let creating = $state(false);
  let expanded = $state({});
  let form = $state({ owner: '', project: '', expiry: '' });

  let published = $derived(aliases.filter((item) => item.published));
  let keyword = $state('');
  $effect(() => { keyword; page = 1; counted = false; });
  let statusFilter = $state('');

  let filtered = $derived(
    keys.filter((item) => {
      if (statusFilter === 'active' && !item.active) return false;
      if (statusFilter === 'revoked' && !item.revoked_at) return false;
      if (keyword && !item.project.toLowerCase().includes(keyword.toLowerCase())) return false;
      return true;
    })
  );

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

  function toggleLimits(id) {
    expanded = { ...expanded, [id]: !expanded[id] };
  }

  async function refresh() {
    keys = await get('keys');
  }

  async function search() {
    if (!query.trim()) return;
    await run(async () => {
      users = await get('users?q=' + encodeURIComponent(query.trim()));
    });
  }

  async function create() {
    if (!form.owner || !form.project || selected.length === 0) {
      notify('请选择所有者、填写项目并至少授权一个别名。', 'error');
      return;
    }
    await run(async () => {
      const result = await post('keys', {
        owner_id: form.owner,
        project: form.project,
        alias_ids: selected,
        expires_at: form.expiry ? new Date(form.expiry).toISOString() : null
      });
      plaintext = result.key;
      closeCreate();
      await refresh();
    });
  }

  async function saveGrants() {
    if (!editing) return;
    await run(async () => {
      await put('keys/' + editing.id + '/aliases', { alias_ids: selected });
      editing = null;
      selected = [];
      await refresh();
      notify('授权已更新');
    });
  }

  async function change(item, operation) {
    const label = operation === 'rotate' ? '轮换' : '撤销';
    if (!window.confirm(label + ' ' + item.prefix + '… 后，原密钥立即失效。确认操作？')) return;
    await run(async () => {
      const result = await post('keys/' + item.id + '/' + operation);
      if (result?.key) plaintext = result.key;
      editing = null;
      selected = [];
      await refresh();
      notify(operation === 'rotate' ? '密钥已轮换，请保存新密钥' : '密钥已撤销');
    });
  }

  function startEdit(item) {
    editing = item;
    selected = published.filter((alias) => item.alias_ids.includes(alias.id)).map((alias) => alias.id);
  }

  function toggleAlias(id) {
    selected = selected.includes(id) ? selected.filter((value) => value !== id) : [...selected, id];
  }

  function closeCreate() {
    creating = false;
    form = { owner: '', project: '', expiry: '' };
    selected = [];
    users = [];
    query = '';
  }

  // 明文密钥只展示一次，提供一键复制；非安全上下文降级为选中文本复制。
  async function copySecret() {
    if (!plaintext) return;
    try {
      if (!navigator.clipboard?.writeText) throw new Error('unsupported');
      await navigator.clipboard.writeText(plaintext);
      notify('密钥已复制到剪贴板');
      return;
    } catch {
      // 继续尝试降级方案。
    }
    try {
      const area = document.createElement('textarea');
      area.value = plaintext;
      area.style.position = 'fixed';
      area.style.opacity = '0';
      document.body.appendChild(area);
      area.select();
      const ok = document.execCommand('copy');
      document.body.removeChild(area);
      if (!ok) throw new Error('copy failed');
      notify('密钥已复制到剪贴板');
    } catch {
      notify('复制失败，请手动选择密钥文本复制', 'error');
    }
  }

  function statusOf(item) {
    if (item.revoked_at) return { text: '已撤销', cls: 'danger' };
    if (!item.active) return { text: '已过期', cls: '' };
    return { text: '有效', cls: 'success' };
  }

  onMount(() => { void run(refresh); });
</script>

<div class="page-fill">
  <PageToolbar title="访问密钥">
    {#snippet right()}
      {#if canWrite}
        <button disabled={busy} onclick={() => (creating = true)}><Plus size={15} /> 新建密钥</button>
      {/if}
    {/snippet}
    {#snippet filters()}
      <QueryBar loading={busy} onSearch={() => {}} onReset={() => { keyword = ''; statusFilter = ''; }}>
        <label>项目<input bind:value={keyword} placeholder="按项目筛选" /></label>
        <label>状态
          <select bind:value={statusFilter}>
            <option value="">全部</option>
            <option value="active">有效</option>
            <option value="revoked">已撤销</option>
          </select>
        </label>
      </QueryBar>
    {/snippet}
  </PageToolbar>

  <div class="panel">
    <div class={['table-scroll', { 'table-busy': busy }]}>
      <table class="data-table">
        <thead>
          <tr><th>项目</th><th>前缀</th><th>状态</th><th>所有者</th><th>授权别名</th><th>到期时间</th><th>操作</th></tr>
        </thead>
        <tbody>
          {#each paged as item (item.id)}
            {const st = $derived(statusOf(item))}
            <tr>
              <td class="strong-cell">{item.project}</td>
              <td><code>{item.prefix}…</code></td>
              <td><span class={['status-link', { 'success': st.cls === 'success', 'danger': st.cls === 'danger' }]}>{st.text}</span></td>
              <td><code class="owner-id" title={item.owner_id}>{item.owner_id}</code></td>
              <td class="wrap-cell">
                {aliases.filter((a) => item.alias_ids.includes(a.id)).map((a) => a.name).join('、') || '无'}
              </td>
              <td>{item.expires_at ? dateTime(item.expires_at) : '长期有效'}</td>
              <td>
                <div class="row-actions">
                  <button
                    class={['ghost small', { 'active': expanded[item.id] }]}
                    onclick={() => toggleLimits(item.id)}
                    title="限流与月度预算"
                    aria-label="限流与月度预算"
                    aria-expanded={!!expanded[item.id]}
                  ><SlidersHorizontal size={14} /></button>
                  {#if canWrite && item.active}
                    <button class="ghost small" onclick={() => startEdit(item)} title="编辑授权" aria-label="编辑授权"><Pencil size={14} /></button>
                    <button class="ghost small" onclick={() => change(item, 'rotate')} title="轮换" aria-label="轮换"><RotateCw size={14} /></button>
                    <button class="ghost small danger-text" onclick={() => change(item, 'revoke')} title="撤销" aria-label="撤销"><Ban size={14} /></button>
                  {/if}
                </div>
              </td>
            </tr>
            {#if expanded[item.id]}
              <tr class="limits-row">
                <td colspan="7"><KeyLimits item={item} {canWrite} /></td>
              </tr>
            {/if}
          {:else}
            <tr class="empty-row"><td colspan="7"><div class="table-empty"><Inbox size={26} /><span>{busy ? '读取中…' : '暂无访问密钥'}</span></div></td></tr>
          {/each}
        </tbody>
      </table>
    </div>
      <Pager page={page} pageSize={PAGE_SIZE} total={counted ? filtered.length : null}
        hasMore={page * PAGE_SIZE < filtered.length} onChange={(p) => { counted = true; page = p; }} />
  </div>
</div>

<Modal open={creating} title="新建访问密钥" onClose={closeCreate}>
  <div class="form-body">
    <label>搜索 eadm 用户
      <span class="inline">
        <input bind:value={query} placeholder="登录名或姓名" maxlength="50" onkeydown={(e) => e.key === 'Enter' && search()} />
        <button class="ghost" onclick={search} disabled={busy || !query.trim()}>搜索</button>
      </span>
    </label>
    <label>所有者
      <select bind:value={form.owner}>
        <option value="">选择搜索结果</option>
        {#each users as user (user.id)}
          <option value={user.id}>{user.username}（{user.loginname}）</option>
        {/each}
      </select>
    </label>
    <label>项目<input bind:value={form.project} maxlength="100" placeholder="例如：内部数据同步" /></label>
    <label>到期时间（可选）<input type="datetime-local" bind:value={form.expiry} /></label>
    <div class="field-block">
      <div class="field-head">
        <span>授权别名（至少选择一个）</span>
        <span class="picker-actions">
          <button class="link-button" onclick={() => (selected = published.map((alias) => alias.id))}>全选</button>
          <button class="link-button" onclick={() => (selected = [])}>清空</button>
        </span>
      </div>
      <div class="alias-picker" role="group" aria-label="授权别名">
        {#each published as alias (alias.id)}
          <label class={['alias-option', { 'checked': selected.includes(alias.id) }]}>
            <input type="checkbox" checked={selected.includes(alias.id)} onchange={() => toggleAlias(alias.id)} />
            <span>{alias.name}</span>
          </label>
        {:else}
          <p class="record-count">还没有已发布的别名。</p>
        {/each}
      </div>
    </div>
    <div class="form-actions">
      <button onclick={create} disabled={busy}>{busy ? '创建中…' : '创建密钥'}</button>
    </div>
  </div>
</Modal>

<Modal open={!!editing} title={'编辑 ' + (editing?.prefix ?? '') + '… 的授权'} onClose={() => { editing = null; selected = []; }}>
  <div class="form-body">
    <div class="field-block">
      <div class="field-head">
        <span>授权别名</span>
        <span class="picker-actions">
          <button class="link-button" onclick={() => (selected = published.map((alias) => alias.id))}>全选</button>
          <button class="link-button" onclick={() => (selected = [])}>清空</button>
        </span>
      </div>
      <div class="alias-picker" role="group" aria-label="授权别名">
        {#each published as alias (alias.id)}
          <label class={['alias-option', { 'checked': selected.includes(alias.id) }]}>
            <input type="checkbox" checked={selected.includes(alias.id)} onchange={() => toggleAlias(alias.id)} />
            <span>{alias.name}</span>
          </label>
        {:else}
          <p class="record-count">还没有已发布的别名。</p>
        {/each}
      </div>
    </div>
    <div class="form-actions">
      <button onclick={saveGrants} disabled={busy}>保存授权</button>
      <button class="ghost" onclick={() => { editing = null; selected = []; }}><X size={15} /> 取消</button>
    </div>
  </div>
</Modal>

<Modal open={!!plaintext} title="请立即保存密钥" onClose={() => (plaintext = '')}>
  <div class="form-body">
    <p class="record-count">关闭后无法再次查看，请复制到安全的位置。</p>
    <code class="secret">{plaintext}</code>
    <div class="form-actions">
      <button class="ghost" onclick={copySecret}><Copy size={15} /> 复制密钥</button>
      <button onclick={() => (plaintext = '')}>已保存，关闭</button>
    </div>
  </div>
</Modal>

<style>
  .strong-cell { font-weight: 650; color: var(--text); }
  .wrap-cell { white-space: normal; }
  .limits-row td { background: var(--surface-subtle); padding: 0; }
  .form-body { display: flex; flex-direction: column; gap: 16px; padding: 4px 0 0; }
  .form-body label { display: flex; flex-direction: column; gap: 7px; color: var(--text-secondary); font-size: 12px; font-weight: 550; }
  .inline { display: flex; gap: 8px; }
  .inline input { flex: 1; }
  .form-actions { display: flex; justify-content: flex-end; gap: 10px; margin-top: 4px; }
  .secret { display: block; padding: 14px; border-radius: 10px; background: var(--surface-subtle); border: 1px solid var(--border); overflow-wrap: anywhere; font-size: 13px; user-select: all; }
  .field-block { display: flex; flex-direction: column; gap: 8px; }
  .field-head { display: flex; align-items: center; justify-content: space-between; gap: 12px; color: var(--text-secondary); font-size: 12px; font-weight: 550; }
  .picker-actions { display: inline-flex; gap: 10px; }
  .alias-picker {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(150px, 1fr));
    gap: 8px;
    max-height: 210px;
    overflow-y: auto;
    padding: 10px;
    border: 1px solid var(--border-soft);
    border-radius: 10px;
    background: var(--surface-subtle);
  }
  .alias-picker .alias-option {
    display: flex;
    flex-direction: row;
    align-items: center;
    justify-content: flex-start;
    gap: 8px;
    padding: 8px 10px;
    border: 1px solid transparent;
    border-radius: 8px;
    color: var(--text-secondary);
    font-size: 13px;
    font-weight: 500;
    cursor: pointer;
    transition: background .14s ease, border-color .14s ease, color .14s ease;
  }
  .alias-picker .alias-option:hover { background: var(--surface); }
  .alias-picker .alias-option.checked { color: var(--text); border-color: color-mix(in srgb, var(--primary) 45%, transparent); background: var(--primary-soft); }
  .alias-picker .alias-option input[type="checkbox"] { width: 15px; height: 15px; min-height: 0; padding: 0; margin: 0; accent-color: var(--primary); flex-shrink: 0; }
  .ghost.small { width: 30px; height: 30px; padding: 0; }
  .ghost.small.active { color: var(--primary); background: var(--primary-soft); border-color: color-mix(in srgb, var(--primary) 35%, transparent); }
  .owner-id { color: var(--text-secondary); font-size: 12px; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
  .danger-text { color: var(--danger); }
</style>
