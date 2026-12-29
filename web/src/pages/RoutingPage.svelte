<script>
  import { onMount } from 'svelte';
  import { Plus, Trash2, Rocket, RotateCcw, Power, Inbox } from '@lucide/svelte';
  import { get, post, put } from '../api.js';
  import { dateTime } from '../api.js';
  import PageToolbar from '../components/PageToolbar.svelte';
  import QueryBar from '../components/QueryBar.svelte';
  import EmptyState from '../components/EmptyState.svelte';
  import Pager from '../components/Pager.svelte';
  import Modal from '../components/Modal.svelte';
  import Drawer from '../components/Drawer.svelte';

  // 模型与路由：维护别名草稿线路，模拟选路后发布；支持回滚到历史修订。
  let { canWrite = false, onCatalogChange = () => {} } = $props();

  let aliases = $state([]);
  let channels = $state([]);
  let models = $state([]);
  let alias = $state(null);
  let routes = $state([]);
  let revisions = $state([]);
  let busy = $state(false);
  let error = $state('');
  let feedback = $state('');
  let creating = $state(false);
  let aliasName = $state('');
  let picker = $state('');
  let keyword = $state('');
  $effect(() => { keyword; page = 1; });

  let filtered = $derived(
    keyword ? aliases.filter((item) => item.name.toLowerCase().includes(keyword.toLowerCase())) : aliases
  );

  const PAGE_SIZE = 10;
  let page = $state(1);
  let paged = $derived(filtered.slice((page - 1) * PAGE_SIZE, page * PAGE_SIZE));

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

  async function refresh() {
    [aliases, channels] = await Promise.all([get('aliases'), get('channels')]);
    const all = [];
    for (const item of channels) all.push(...(await get('channels/' + item.id + '/models')));
    models = all;
    onCatalogChange({ channels, models });
  }

  async function open(item) {
    await run(async () => {
      const path = 'aliases/' + item.id;
      const [current, draft, history] = await Promise.all([
        get(path),
        get(path + '/simulate'),
        get(path + '/revisions')
      ]);
      alias = current;
      routes = draft;
      revisions = history;
      picker = '';
    });
  }

  async function createAlias() {
    if (!aliasName.trim()) return;
    await run(async () => {
      const created = await post('aliases', { name: aliasName.trim() });
      aliasName = '';
      creating = false;
      await refresh();
      await open(created);
      feedback = '别名已创建，请配置线路后发布';
    });
  }

  async function addRoute() {
    if (!alias || !picker) return;
    routes = [...routes, { channel_model_id: picker, priority: 0, weight: 1 }];
    picker = '';
  }

  async function saveRoutes() {
    if (!alias) return;
    await run(async () => {
      const payload = routes.map(({ channel_model_id, priority, weight }) => ({
        channel_model_id,
        priority: Number(priority),
        weight: Number(weight)
      }));
      await put('aliases/' + alias.id + '/routes', { routes: payload });
      await open(alias);
      feedback = '草稿已保存';
    });
  }

  async function action(name, body = {}) {
    if (!alias) return;
    await run(async () => {
      await post('aliases/' + alias.id + '/' + name, body);
      await refresh();
      await open(alias);
      feedback = name === 'publish' ? '已发布新修订' : name === 'disable' ? '别名已停用' : '已回滚并发布';
    });
  }

  function modelLabel(id) {
    const model = models.find((item) => item.id === id);
    if (!model) return id;
    const channel = channels.find((item) => item.id === model.channel_id);
    return (channel?.name ?? '') + ' / ' + model.upstream_model;
  }

  function eligibleLabel(route) {
    if (route.eligible === undefined) return { text: '未保存', cls: '' };
    if (route.eligible) return { text: '可用', cls: 'success' };
    return { text: route.excluded_reason === 'circuit_open' ? '熔断中' : '不可用', cls: 'danger' };
  }

  onMount(() => { void run(refresh); });
</script>

<div class="page-fill">
  <PageToolbar title="模型与路由">
    {#snippet right()}
      {#if canWrite}
        <button onclick={() => { creating = true; error = ''; }}><Plus size={15} /> 新增别名</button>
      {/if}
    {/snippet}
    {#snippet filters()}
      <QueryBar loading={busy} onSearch={() => {}} onReset={() => (keyword = '')}>
        <label>别名<input bind:value={keyword} placeholder="按名称筛选" /></label>
      </QueryBar>
    {/snippet}
  </PageToolbar>

  {#if error}<div class="panel"><div class="page-pad"><EmptyState kind="error" text={error} /></div></div>{/if}
  {#if feedback}<div class="panel"><div class="page-pad"><p class="status-link success">{feedback}</p></div></div>{/if}

  <div class="panel">
    <div class="table-scroll" class:table-busy={busy}>
      <table class="data-table">
        <thead><tr><th>别名</th><th>状态</th><th>当前修订</th></tr></thead>
        <tbody>
          {#each paged as item (item.id)}
            <tr class="clickable" class:selected={alias?.id === item.id} onclick={() => open(item)}>
              <td class="strong-cell">{item.name}</td>
              <td><span class="status-link" class:success={item.published} class:danger={!item.published}>{item.published ? '已发布' : '未发布'}</span></td>
              <td>{item.current_revision ?? '—'}</td>
            </tr>
          {:else}
            <tr class="empty-row"><td colspan="3"><div class="table-empty"><Inbox size={26} /><span>暂无别名</span></div></td></tr>
          {/each}
        </tbody>
      </table>
    </div>
      <Pager page={page} pageSize={PAGE_SIZE} total={filtered.length}
        hasMore={page * PAGE_SIZE < filtered.length} onChange={(p) => (page = p)} />
  </div>
</div>

<Drawer open={!!alias} title={(alias?.name ?? '') + ' 的路由'} onClose={() => (alias = null)}>
  {#if alias}
    <div class="drawer-body">
      <div class="publish">
        <h3>草稿线路</h3>
        <p class="record-count">可用状态来自一次模拟选路，不会发出真实请求。</p>
        <div class="table-scroll">
          <table class="data-table">
            <thead><tr><th>候选线路</th><th>状态</th><th>优先级</th><th>权重</th><th></th></tr></thead>
            <tbody>
              {#each routes as route, index (route.channel_model_id)}
                {@const st = eligibleLabel(route)}
                <tr>
                  <td>{modelLabel(route.channel_model_id)}</td>
                  <td><span class="status-link" class:success={st.cls === 'success'} class:danger={st.cls === 'danger'}>{st.text}</span></td>
                  <td><input type="number" min="0" bind:value={route.priority} disabled={!canWrite} /></td>
                  <td><input type="number" min="1" bind:value={route.weight} disabled={!canWrite} /></td>
                  <td>
                    {#if canWrite}
                      <button class="ghost small" aria-label="移除线路" onclick={() => (routes = routes.filter((_, i) => i !== index))}>
                        <Trash2 size={14} />
                      </button>
                    {/if}
                  </td>
                </tr>
              {:else}
                <tr class="empty-row"><td colspan="5"><div class="table-empty"><Inbox size={26} /><span>暂无线路</span></div></td></tr>
              {/each}
            </tbody>
          </table>
        </div>

        {#if canWrite}
          <div class="inline-form">
            <select bind:value={picker}>
              <option value="">选择候选模型</option>
              {#each models.filter((m) => !routes.some((r) => r.channel_model_id === m.id)) as model (model.id)}
                <option value={model.id}>{modelLabel(model.id)}</option>
              {/each}
            </select>
            <button class="ghost" onclick={addRoute} disabled={!picker}><Plus size={15} /> 添加线路</button>
          </div>
          <div class="actions-row">
            <button onclick={saveRoutes} disabled={busy}>保存草稿</button>
            <button onclick={() => action('publish')} disabled={busy}><Rocket size={15} /> 发布已保存草稿</button>
            {#if alias.published}
              <button class="ghost danger-text" onclick={() => action('disable')} disabled={busy}><Power size={15} /> 停用别名</button>
            {/if}
          </div>
        {/if}
      </div>

      {#if revisions.length}
        <div class="publish">
          <h3>发布修订</h3>
          <p class="record-count">回滚会用历史线路生成新修订，草稿保持不变。</p>
          <div class="table-scroll">
            <table class="data-table">
              <thead><tr><th>修订</th><th>线路</th><th>发布时间</th><th></th></tr></thead>
              <tbody>
                {#each revisions as revision (revision.revision)}
                  <tr>
                    <td class="strong-cell">
                      {revision.revision}
                      {#if revision.revision === alias.current_revision}<span class="pill">当前</span>{/if}
                    </td>
                    <td class="wrap-cell">
                      {revision.candidates.map((item) => item.upstream_model).join('、')}
                      {#if revision.source_revision}<span class="cell-sub">回滚自修订 {revision.source_revision}</span>{/if}
                    </td>
                    <td>{dateTime(revision.published_at)}</td>
                    <td>
                      {#if canWrite && revision.revision !== alias.current_revision}
                        <button
                          class="ghost small"
                          onclick={() => {
                            if (confirm('将修订 ' + revision.revision + ' 中当前可用的线路发布为新修订？')) {
                              void action('rollback', { revision: revision.revision });
                            }
                          }}
                        ><RotateCcw size={14} /> 回滚</button>
                      {/if}
                    </td>
                  </tr>
                {/each}
              </tbody>
            </table>
          </div>
        </div>
      {/if}
    </div>
  {/if}
</Drawer>

<Modal open={creating} title="新增别名" onClose={() => (creating = false)}>
  <div class="form-body">
    <label>别名<input bind:value={aliasName} maxlength="100" placeholder="例如：code-fast" /></label>
    <p class="record-count">只能包含字母、数字、下划线、点与连字符。</p>
    <div class="form-actions">
      <button onclick={createAlias} disabled={busy || !aliasName.trim()}>创建</button>
    </div>
  </div>
</Modal>

<style>
  .page-pad { padding: 16px 24px; display: flex; flex-direction: column; gap: 14px; }
  .clickable { cursor: pointer; }
  .clickable.selected { background: var(--primary-soft); }
  .strong-cell { font-weight: 650; color: var(--text); }
  .wrap-cell { white-space: normal; }
  .inline-form { display: flex; gap: 10px; align-items: center; }
  .inline-form select { min-width: 260px; }
  .actions-row { display: flex; flex-wrap: wrap; gap: 10px; }
  .form-body { display: flex; flex-direction: column; gap: 16px; padding: 18px 20px 20px; }
  .form-body label { display: flex; flex-direction: column; gap: 7px; color: var(--text-secondary); font-size: 12px; font-weight: 550; }
  .form-actions { display: flex; justify-content: flex-end; gap: 10px; }
  .danger-text { color: var(--danger); }
  .ghost.small { width: 30px; height: 30px; padding: 0; }
</style>
