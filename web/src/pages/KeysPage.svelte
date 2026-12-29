<script>
  import { onMount } from 'svelte';
  import { Plus, Pencil, RotateCw, Ban, X, Inbox } from '@lucide/svelte';
  import { get, post, put } from '../api.js';
  import { dateTime } from '../api.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import QueryBar from '../components/QueryBar.svelte';
  import EmptyState from '../components/EmptyState.svelte';
  import Pager from '../components/Pager.svelte';
  import Modal from '../components/Modal.svelte';
  import KeyLimits from '../components/KeyLimits.svelte';

  // 访问密钥：面向 eadm 用户签发 gw_ 密钥，限定可用别名，并支持轮换与撤销。
  let { aliases = [], canWrite = false } = $props();

  let keys = $state([]);
  let users = $state([]);
  let query = $state('');
  let busy = $state(false);
  let error = $state('');
  let plaintext = $state('');
  let editing = $state(null);
  let selected = $state([]);
  let creating = $state(false);
  let form = $state({ owner: '', project: '', expiry: '' });

  let published = $derived(aliases.filter((item) => item.published));
  let keyword = $state('');
  $effect(() => { keyword; page = 1; });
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
  let paged = $derived(filtered.slice((page - 1) * PAGE_SIZE, page * PAGE_SIZE));

  async function run(task) {
    if (busy) return;
    busy = true;
    error = '';
    try {
      await task();
    } catch (failure) {
      error = failure.message;
    } finally {
      busy = false;
    }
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
      error = '请选择所有者、填写项目并至少授权一个别名。';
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
      creating = false;
      form = { owner: '', project: '', expiry: '' };
      selected = [];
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
    });
  }

  function startEdit(item) {
    editing = item;
    selected = published.filter((alias) => item.alias_ids.includes(alias.id)).map((alias) => alias.id);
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
        <button onclick={() => { creating = true; error = ''; }}><Plus size={15} /> 新建密钥</button>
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

  {#if error}<div class="panel"><div class="page-pad"><EmptyState kind="error" text={error} /></div></div>{/if}

  <div class="panel">
    <div class="table-scroll" class:table-busy={busy}>
      <table class="data-table">
        <thead>
          <tr><th>项目</th><th>前缀</th><th>状态</th><th>所有者</th><th>授权别名</th><th>到期时间</th><th>操作</th></tr>
        </thead>
        <tbody>
          {#each paged as item (item.id)}
            {@const st = statusOf(item)}
            <tr>
              <td class="strong-cell">{item.project}</td>
              <td><code>{item.prefix}…</code></td>
              <td><span class="status-link" class:success={st.cls === 'success'} class:danger={st.cls === 'danger'}>{st.text}</span></td>
              <td>{item.owner_id}</td>
              <td class="wrap-cell">
                {aliases.filter((a) => item.alias_ids.includes(a.id)).map((a) => a.name).join('、') || '无'}
              </td>
              <td>{item.expires_at ? dateTime(item.expires_at) : '长期有效'}</td>
              <td>
                <div class="row-actions">
                  {#if canWrite && item.active}
                    <button class="ghost small" onclick={() => startEdit(item)} title="编辑授权"><Pencil size={14} /></button>
                    <button class="ghost small" onclick={() => change(item, 'rotate')} title="轮换"><RotateCw size={14} /></button>
                    <button class="ghost small danger-text" onclick={() => change(item, 'revoke')} title="撤销"><Ban size={14} /></button>
                  {/if}
                </div>
              </td>
            </tr>
            {#if canWrite}
              <tr class="limits-row">
                <td colspan="7"><KeyLimits api={(p, m, b) => (m === 'GET' ? get(p) : put(p, b))} item={item} {canWrite} /></td>
              </tr>
            {/if}
          {:else}
            <tr class="empty-row"><td colspan="7"><div class="table-empty"><Inbox size={26} /><span>暂无访问密钥</span></div></td></tr>
          {/each}
        </tbody>
      </table>
    </div>
      <Pager page={page} pageSize={PAGE_SIZE} total={filtered.length}
        hasMore={page * PAGE_SIZE < filtered.length} onChange={(p) => (page = p)} />
  </div>
</div>

<Modal open={creating} title="新建访问密钥" onClose={() => (creating = false)}>
  <div class="form-body">
    <label>搜索 eadm 用户
      <span class="inline">
        <input bind:value={query} placeholder="登录名或姓名" maxlength="50" onkeydown={(e) => e.key === 'Enter' && search()} />
        <button class="ghost" onclick={search}>搜索</button>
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
    <label>授权别名（可多选）
      <select multiple bind:value={selected} size={Math.min(8, Math.max(3, published.length))}>
        {#each published as alias (alias.id)}
          <option value={alias.id}>{alias.name}</option>
        {/each}
      </select>
    </label>
    <div class="form-actions">
      <button onclick={create} disabled={busy}>{busy ? '创建中…' : '创建密钥'}</button>
    </div>
  </div>
</Modal>

<Modal open={!!editing} title={'编辑 ' + (editing?.prefix ?? '') + '… 的授权'} onClose={() => { editing = null; selected = []; }}>
  <div class="form-body">
    <label>授权别名（可多选）
      <select multiple bind:value={selected} size={Math.min(8, Math.max(3, published.length))}>
        {#each published as alias (alias.id)}
          <option value={alias.id}>{alias.name}</option>
        {/each}
      </select>
    </label>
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
      <button onclick={() => (plaintext = '')}>已保存，关闭</button>
    </div>
  </div>
</Modal>

<style>
  .page-pad { padding: 16px 24px; }
  .strong-cell { font-weight: 650; color: var(--text); }
  .wrap-cell { white-space: normal; }
  .limits-row td { background: var(--surface-subtle); padding: 0; }
  .form-body { display: flex; flex-direction: column; gap: 16px; padding: 18px 20px 20px; }
  .form-body label { display: flex; flex-direction: column; gap: 7px; color: var(--text-secondary); font-size: 12px; font-weight: 550; }
  .inline { display: flex; gap: 8px; }
  .inline input { flex: 1; }
  .form-actions { display: flex; justify-content: flex-end; gap: 10px; margin-top: 4px; }
  .secret { display: block; padding: 14px; border-radius: 10px; background: var(--surface-subtle); border: 1px solid var(--border); overflow-wrap: anywhere; font-size: 13px; }
  .ghost.small { width: 30px; height: 30px; padding: 0; }
  .danger-text { color: var(--danger); }
</style>
