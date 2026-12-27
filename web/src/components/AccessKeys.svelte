<script>
  import KeyLimits from './KeyLimits.svelte';
  import { onMount } from 'svelte';

  let { api, aliases, canWrite } = $props();
  let keys = $state([]);
  let users = $state([]);
  let query = $state('');
  let busy = $state(false);
  let error = $state('');
  let plaintext = $state('');
  let editing = $state(null);
  let selected = $state([]);
  let published = $derived(aliases.filter(item => item.published));

  async function run(task) {
    if (busy) return;
    busy = true;
    error = '';
    try { await task(); }
    catch (failure) { error = failure.message; }
    finally { busy = false; }
  }

  async function refresh() {
    keys = await api('keys');
  }

  function search(event) {
    event.preventDefault();
    void run(async () => { users = await api('users?q=' + encodeURIComponent(query)); });
  }

  function save(event) {
    event.preventDefault();
    const form = event.currentTarget;
    const data = new FormData(form);
    void run(async () => {
      if (editing) {
        await api('keys/' + editing.id + '/aliases', 'PUT', { alias_ids: selected });
      } else {
        const expiry = data.get('expiry');
        const result = await api('keys', 'POST', {
          owner_id: data.get('owner'), project: data.get('project'), alias_ids: selected,
          expires_at: expiry ? new Date(expiry).toISOString() : null
        });
        plaintext = result.key;
      }
      editing = null;
      selected = [];
      form.reset();
      await refresh();
    });
  }

  function change(item, operation) {
    const label = operation === 'rotate' ? '轮换' : '撤销';
    if (!window.confirm(label + ' ' + item.prefix + '… 后，原密钥立即失效。确认操作？')) return;
    void run(async () => {
      const result = await api('keys/' + item.id + '/' + operation, 'POST');
      plaintext = result.key || '';
      editing = null;
      selected = [];
      await refresh();
    });
  }

  onMount(() => { void run(refresh); });
</script>

<fieldset disabled={busy}>
  <legend>访问密钥</legend>
  {#if error}<p role="alert">{error}</p>{/if}
  {#if plaintext}
    <p>请立即保存密钥，关闭后无法再次查看。</p>
    <code>{plaintext}</code>
    <button onclick={() => { plaintext = ''; }}>已保存，关闭</button>
  {:else if canWrite}
    {#if !editing}
      <form onsubmit={search}>
        <label>eadm 用户<input bind:value={query} placeholder="登录名或姓名" maxlength="50"></label>
        <button>搜索</button>
      </form>
    {/if}
    <form onsubmit={save}>
      {#if editing}
        <strong>编辑 {editing.prefix}… 的授权</strong>
        <button type="button" onclick={() => { editing = null; selected = []; }}>取消</button>
      {:else}
        <label>所有者<select name="owner" required>
          <option value="">选择搜索结果</option>
          {#each users as user (user.id)}
            <option value={user.id}>{user.username}（{user.loginname}）</option>
          {/each}
        </select></label>
        <label>项目<input name="project" required maxlength="100"></label>
        <label>到期时间（可选）<input name="expiry" type="datetime-local"></label>
      {/if}
      <label>授权别名（可多选）<select multiple bind:value={selected}>
        {#each published as alias (alias.id)}
          <option value={alias.id}>{alias.name}</option>
        {/each}
      </select></label>
      <button>{editing ? '保存授权' : '创建密钥'}</button>
    </form>
  {/if}
  {#each keys as item (item.id)}
    <article>
      <strong>{item.project} · {item.prefix}…</strong>
      <span>{item.revoked_at ? '已撤销' : item.active ? '有效' : '已过期'}</span>
      <p>所有者 {item.owner_id} · {item.expires_at ? new Date(item.expires_at).toLocaleString() + ' 到期' : '长期有效'}</p>
      <p>授权别名　{aliases.filter(alias => item.alias_ids.includes(alias.id)).map(alias => alias.name).join('、') || '无'}</p>
      {#if canWrite && item.active && !plaintext}
        <button onclick={() => {
          editing = item;
          selected = published.filter(alias => item.alias_ids.includes(alias.id)).map(alias => alias.id);
        }}>编辑授权</button>
        <button onclick={() => change(item, 'rotate')}>轮换</button>
        <button onclick={() => change(item, 'revoke')}>撤销</button>
      {/if}
      <KeyLimits {api} {item} {canWrite} />
    </article>
  {:else}
    <p>暂无访问密钥</p>
  {/each}
</fieldset>

<style>
  fieldset { min-width: 0; margin: 12px 0; padding: 16px; border: 1px solid #e2e8f0; border-radius: 10px; background: white; }
  legend { font-weight: 650; }
  form { display: flex; flex-wrap: wrap; align-items: end; gap: 10px; margin-block: 14px; }
  label { display: grid; gap: 4px; }
  input, select, button { padding: 6px 10px; font: inherit; border-radius: 6px; border: 1px solid #94a3b8; }
  button { cursor: pointer; background: #eff6ff; color: #1d4ed8; }
  article { padding: 14px 0; border-top: 1px solid #e2e8f0; overflow-wrap: anywhere; }
  span { margin-left: 10px; }
  code { display: block; overflow-wrap: anywhere; padding: 12px; background: #eff6ff; }
  [role=alert] { color: #991b1b; }
</style>
