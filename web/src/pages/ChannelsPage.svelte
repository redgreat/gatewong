<script>
  import { onMount } from 'svelte';
  import { Plus, Plug, Power, Trash2, ShieldAlert, Inbox } from '@lucide/svelte';
  import { get, post, patch, del, dateTime, tokens } from '../api.js';
  import { notify } from '../toast.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import QueryBar from '../components/QueryBar.svelte';
  import Pager from '../components/Pager.svelte';
  import Modal from '../components/Modal.svelte';
  import Drawer from '../components/Drawer.svelte';

  // 渠道管理：先建供应商，再建渠道；探测通过后启用，然后添加上游模型。
  const protocols = {
    openai_compatible: 'OpenAI Chat Completions',
    openai_responses: 'OpenAI Responses',
    anthropic_messages: 'Anthropic Messages',
    gemini: 'Gemini'
  };
  const states = { pending: '待验证', active: '已启用', disabled: '已停用' };

  let { canWrite = false, onCatalogChange = () => {} } = $props();

  let providers = $state([]);
  let channels = $state([]);
  let models = $state([]);
  let channel = $state(null);
  let channelModels = $state([]);
  let references = $state(null);
  let busy = $state(false);
  let creating = $state(false);
  let providerName = $state('');
  let keyword = $state('');
  $effect(() => { keyword; page = 1; counted = false; });
  let statusFilter = $state('');

  let filtered = $derived(
    channels.filter((item) => {
      if (statusFilter && item.status !== statusFilter) return false;
      if (keyword && !item.name.toLowerCase().includes(keyword.toLowerCase())) return false;
      return true;
    })
  );

  let form = $state({ provider_id: '', protocol: 'openai_compatible', name: '', base_url: '', secret: '' });
  let editForm = $state(null);
  let modelForm = $state({ upstream_model: '', input_token_bound: '', output_token_bound: '' });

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

  async function refresh() {
    const [providerList, channelList] = await Promise.all([get('providers'), get('channels')]);
    const modelLists = await Promise.all(
      channelList.map((item) => get('channels/' + item.id + '/models'))
    );
    providers = providerList;
    channels = channelList;
    models = modelLists.flat();
    onCatalogChange({ channels, models });
  }

  async function open(item) {
    await run(async () => {
      channel = await get('channels/' + item.id);
      channelModels = await get('channels/' + item.id + '/models');
      references = null;
      editForm = {
        protocol: channel.protocol,
        name: channel.name,
        base_url: channel.base_url,
        billing_mode: channel.billing_mode,
        secret: ''
      };
      modelForm = { upstream_model: '', input_token_bound: '', output_token_bound: '' };
    });
  }

  async function createProvider() {
    if (!providerName.trim()) return;
    await run(async () => {
      await post('providers', { name: providerName.trim() });
      providerName = '';
      await refresh();
      notify('供应商已创建');
    });
  }

  async function createChannel() {
    if (!form.provider_id || !form.name || !form.base_url || !form.secret) {
      notify('请填写供应商、名称、上游地址与密钥。', 'error');
      return;
    }
    await run(async () => {
      const created = await post('channels', { ...form });
      creating = false;
      form = { provider_id: '', protocol: 'openai_compatible', name: '', base_url: '', secret: '' };
      await refresh();
      await open(created);
      notify('渠道已创建，请先探测连通性再启用');
    });
  }

  async function saveChannel() {
    if (!channel || !editForm) return;
    await run(async () => {
      const data = { ...editForm };
      if (!data.secret) delete data.secret;
      if (data.protocol === channel.protocol) delete data.protocol;
      channel = await patch('channels/' + channel.id, data);
      references = null;
      await refresh();
      notify('渠道已保存，地址或密钥变更后需要重新探测');
    });
  }

  async function action(name) {
    if (!channel) return;
    await run(async () => {
      if (name === 'delete') {
        await del('channels/' + channel.id);
        channel = null;
        channelModels = [];
        await refresh();
        notify('渠道已删除');
        return;
      }
      if (name === 'references') {
        references = await get('channels/' + channel.id + '/references');
        return;
      }
      const result = await post('channels/' + channel.id + '/' + name);
      if (name === 'test') notify(result.ok ? '探测通过' : '探测失败（' + (result.error ?? '未知') + '）', result.ok ? 'info' : 'error');
      else if (name === 'activate') notify('渠道已启用');
      else if (name === 'disable') notify('渠道已停用');
      channel = await get('channels/' + channel.id);
      await refresh();
    });
  }

  async function addModel() {
    if (!channel || !modelForm.upstream_model) return;
    await run(async () => {
      const capabilities = {};
      for (const key of ['input_token_bound', 'output_token_bound']) {
        if (modelForm[key]) capabilities[key] = Number(modelForm[key]);
      }
      await post('channels/' + channel.id + '/models', {
        upstream_model: modelForm.upstream_model,
        capabilities
      });
      modelForm = { upstream_model: '', input_token_bound: '', output_token_bound: '' };
      channelModels = await get('channels/' + channel.id + '/models');
      await refresh();
      notify('模型已添加');
    });
  }

  function statusOf(status) {
    return { pending: 'pending', active: 'success', disabled: 'danger' }[status] ?? '';
  }

  onMount(() => { void run(refresh); });
</script>

<div class="page-fill">
  <PageToolbar title="渠道">
    {#snippet right()}
      {#if canWrite}
        <button onclick={() => (creating = true)}><Plus size={15} /> 新建渠道</button>
      {/if}
    {/snippet}
    {#snippet filters()}
      <QueryBar loading={busy} onSearch={() => {}} onReset={() => { keyword = ''; statusFilter = ''; }}>
        <label>渠道名称<input bind:value={keyword} placeholder="按名称筛选" /></label>
        <label>状态
          <select bind:value={statusFilter}>
            <option value="">全部</option>
            <option value="pending">待验证</option>
            <option value="active">已启用</option>
            <option value="disabled">已停用</option>
          </select>
        </label>
      </QueryBar>
    {/snippet}
  </PageToolbar>

  <div class="panel">
    <div class="table-scroll" class:table-busy={busy}>
      <table class="data-table">
        <thead>
          <tr><th>渠道</th><th>协议</th><th>计费</th><th>状态</th><th>探测错误</th><th>上游地址</th></tr>
        </thead>
        <tbody>
          {#each paged as item (item.id)}
            <tr class="clickable" class:selected={channel?.id === item.id} onclick={() => open(item)}>
              <td class="strong-cell">{item.name}</td>
              <td>{protocols[item.protocol] ?? item.protocol}</td>
              <td>{item.billing_mode === 'subscription' ? '订阅' : '按量'}</td>
              <td><span class="status-link" class:success={item.status === 'active'} class:danger={item.status === 'disabled'}>{states[item.status] ?? item.status}</span></td>
              <td class="wrap-cell">{item.probe_error ?? '—'}</td>
              <td class="wrap-cell">{item.base_url}</td>
            </tr>
          {:else}
            <tr class="empty-row"><td colspan="6"><div class="table-empty"><Inbox size={26} /><span>{busy ? '读取中…' : '暂无渠道，先新增供应商与渠道'}</span></div></td></tr>
          {/each}
        </tbody>
      </table>
    </div>
      <Pager page={page} pageSize={PAGE_SIZE} total={counted ? filtered.length : null}
        hasMore={page * PAGE_SIZE < filtered.length} onChange={(p) => { counted = true; page = p; }} />
    {#if canWrite}
      <div class="provider-strip">
        <span class="provider-title">供应商</span>
        <div class="provider-list">
          {#each providers as provider (provider.id)}
            <span class="pill">{provider.name}</span>
          {:else}
            <span class="record-count">还没有供应商，先在右侧新增一个。</span>
          {/each}
        </div>
        <div class="inline-form">
          <input bind:value={providerName} placeholder="新增供应商名称" maxlength="100" />
          <button class="ghost" onclick={createProvider} disabled={busy || !providerName.trim()}>新增供应商</button>
        </div>
      </div>
    {/if}
  </div>
</div>

<Drawer open={!!channel} title={channel?.name ?? '渠道'} onClose={() => (channel = null)}>
  {#if channel}
    <div class="drawer-body">
      <div class="detail-head">
        <span class="status-link" class:success={channel.status === 'active'} class:danger={channel.status === 'disabled'}>
          {states[channel.status] ?? channel.status}
        </span>
        <span class="record-count">{protocols[channel.protocol] ?? channel.protocol}</span>
      </div>
      <p class="record-count">{channel.base_url}</p>
      <p class="record-count">
        配置版本 {channel.config_version} · 已验证版本 {channel.verified_version ?? '未验证'} · 上次探测 {dateTime(channel.tested_at)}
      </p>

      {#if canWrite}
        <div class="actions-row">
          <button onclick={() => action('test')} disabled={busy}><Plug size={15} /> 探测连通性</button>
          <button
            disabled={busy || channel.config_version !== channel.verified_version || channel.status === 'active'}
            onclick={() => action('activate')}
          ><Power size={15} /> 启用</button>
          {#if channel.status !== 'disabled'}
            <button class="ghost" onclick={() => action('references')} disabled={busy}><ShieldAlert size={15} /> 检查停用影响</button>
          {/if}
          {#if channel.status === 'pending' && !channel.ever_activated}
            <button class="ghost danger-text" onclick={() => action('delete')} disabled={busy}><Trash2 size={15} /> 删除</button>
          {/if}
        </div>
        {#if references}
          <p class="record-count">
            {references.length ? '当前发布引用：' + references.map((r) => r.name).join('、') : '当前没有发布引用'}
          </p>
          {#if channel.status !== 'disabled'}
            <div class="actions-row">
              <button class="danger-btn" onclick={() => action('disable')} disabled={busy}>确认停用</button>
            </div>
          {/if}
        {/if}
      {/if}

      {#if canWrite && editForm}
        <div class="publish">
          <h3>渠道配置</h3>
          <div class="form-grid">
            <label>协议
              <select bind:value={editForm.protocol}>
                {#each Object.entries(protocols) as [value, label]}<option {value}>{label}</option>{/each}
              </select>
            </label>
            <label>渠道名称<input bind:value={editForm.name} maxlength="100" /></label>
            <label>上游地址<input bind:value={editForm.base_url} type="url" maxlength="512" /></label>
            <label>新密钥（留空则不修改）<input bind:value={editForm.secret} type="password" autocomplete="off" /></label>
            <label>计费模式
              <select bind:value={editForm.billing_mode}>
                <option value="metered">按量</option>
                <option value="subscription">订阅</option>
              </select>
            </label>
          </div>
          <div class="actions-row">
            <button onclick={saveChannel} disabled={busy}>保存渠道</button>
          </div>
        </div>
      {/if}

      <div class="publish">
        <h3>上游模型</h3>
        <div class="table-scroll">
          <table class="data-table">
            <thead><tr><th>上游模型</th><th>输入上界</th><th>输出上界</th></tr></thead>
            <tbody>
              {#each channelModels as model (model.id)}
                <tr>
                  <td class="strong-cell">{model.upstream_model}</td>
                  <td>{model.capabilities?.input_token_bound != null ? tokens(model.capabilities.input_token_bound) : '—'}</td>
                  <td>{model.capabilities?.output_token_bound != null ? tokens(model.capabilities.output_token_bound) : '—'}</td>
                </tr>
              {:else}
                <tr class="empty-row"><td colspan="3"><div class="table-empty"><Inbox size={26} /><span>暂无模型</span></div></td></tr>
              {/each}
            </tbody>
          </table>
        </div>
        {#if canWrite}
          <div class="form-grid">
            <label>上游模型名<input bind:value={modelForm.upstream_model} maxlength="200" /></label>
            <label>可信输入上界<input type="number" min="1" bind:value={modelForm.input_token_bound} /></label>
            <label>默认输出上界<input type="number" min="1" bind:value={modelForm.output_token_bound} /></label>
          </div>
          <div class="actions-row">
            <button onclick={addModel} disabled={busy || !modelForm.upstream_model}>添加模型</button>
          </div>
        {/if}
      </div>
    </div>
  {/if}
</Drawer>

<Modal open={creating} title="新增渠道" wide onClose={() => (creating = false)}>
  <div class="form-body">
    <label>供应商
      <select bind:value={form.provider_id}>
        <option value="">选择供应商</option>
        {#each providers as item (item.id)}<option value={item.id}>{item.name}</option>{/each}
      </select>
    </label>
    <label>协议
      <select bind:value={form.protocol}>
        {#each Object.entries(protocols) as [value, label]}<option {value}>{label}</option>{/each}
      </select>
    </label>
    <label>渠道名称<input bind:value={form.name} maxlength="100" /></label>
    <label>上游地址<input bind:value={form.base_url} type="url" maxlength="512" placeholder="https://api.example.com" /></label>
    <label>上游密钥<input bind:value={form.secret} type="password" autocomplete="off" /></label>
    <p class="record-count">上游 origin 必须已在 GW_UPSTREAM_ORIGINS 中登记。</p>
    <div class="form-actions">
      <button onclick={createChannel} disabled={busy}>{busy ? '创建中…' : '创建渠道'}</button>
    </div>
  </div>
</Modal>

<style>
  .page-pad { padding: 16px 24px; display: flex; flex-direction: column; gap: 14px; }
  .provider-strip {
    display: flex;
    align-items: center;
    gap: 12px;
    flex-wrap: wrap;
    padding: 12px 20px;
    border-top: 1px solid var(--border-soft);
    background: var(--surface-subtle);
    border-radius: 0 0 14px 14px;
  }
  .provider-title { color: var(--text-secondary); font-size: 12px; font-weight: 600; white-space: nowrap; }
  .provider-list { display: flex; flex-wrap: wrap; gap: 6px; flex: 1; min-width: 120px; align-items: center; }
  .clickable { cursor: pointer; }
  .clickable.selected { background: var(--primary-soft); }
  .strong-cell { font-weight: 650; color: var(--text); }
  .wrap-cell { white-space: normal; }
  .inline-form { display: flex; gap: 10px; align-items: center; }
  .inline-form input { flex: 1; min-width: 180px; max-width: 300px; }
  .actions-row { display: flex; flex-wrap: wrap; gap: 10px; }
  .form-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(200px, 1fr)); gap: 14px; }
  .form-grid label, .form-body label { display: flex; flex-direction: column; gap: 7px; color: var(--text-secondary); font-size: 12px; font-weight: 550; }
  .form-body { display: flex; flex-direction: column; gap: 16px; padding: 4px 0 0; }
  .form-actions { display: flex; justify-content: flex-end; gap: 10px; }
  .danger-text { color: var(--danger); }
  .danger-btn { color: var(--danger); border-color: color-mix(in srgb, var(--danger) 40%, transparent); }
</style>
