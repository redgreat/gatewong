<script>
  import Jobs from './Jobs.svelte';
  import Operations from './Operations.svelte';
  import Pricing from './Pricing.svelte';
  import AccessKeys from './AccessKeys.svelte';
  import { onMount } from 'svelte';

  let { account } = $props();
  let canWrite = $derived(account.role === 'admin');
  let operations;
  let providers = $state([]);
  let channels = $state([]);
  let aliases = $state([]);
  let channel = $state(null);
  let alias = $state(null);
  let models = $state([]);
  let routes = $state([]);
  let references = $state(null);
  let revisions = $state([]);
  let busy = $state(false);
  let feedback = $state('');
  let error = $state('');

  const protocols = {openai_compatible:'OpenAI Chat', openai_responses:'OpenAI Responses', anthropic_messages:'Anthropic Messages', gemini:'Gemini'};
  const states = { pending: '待验证', active: '已启用', disabled: '已停用' };
  const errors = {
    invalid_periods: '每组时段须连续覆盖 0 到 1440 分钟。价格须为非负数，最多 8 位小数。',
    invalid_timezone: '请输入有效的时区名称。',
    invalid_expiry: '请选择未来的到期时间。',
    invalid_owner: '用户不可用，请重新搜索。',
    invalid_alias: '授权列表包含未发布的别名，请刷新后重试。',
    inactive_key: '密钥已过期或撤销。',
    csrf: '会话校验失败，请刷新管理台。',
    forbidden: '当前会话没有管理权限。',
    untrusted_upstream: '上游地址未加入允许列表。',
    no_eligible_routes: '草稿缺少已验证且启用的候选线路。',
    channel_not_verified: '请先通过当前配置的连通性探测。',
    channel_not_deletable: '仅可删除未启用过且无引用的待验证渠道。',
    encryption_unavailable: '渠道加密密钥不可用。',
    stale_probe: '渠道配置或探测已更新，请重试。',
    duplicate: '此名称、模型或线路已存在。',
    unauthenticated: '会话已过期，请重新登录。'
  };

  async function api(path, method = 'GET', body) {
    const headers = method === 'GET' ? {} : { 'X-CSRF-Token': account.csrf_token };
    if (body) headers['Content-Type'] = 'application/json';
    const response = await fetch('/api/admin/' + path, {
      method, headers, body: body ? JSON.stringify(body) : undefined, cache: 'no-store'
    });
    const data = await response.json();
    if (!response.ok) {
      if (data.error === 'channel_in_use') {
        throw new Error('停用后以下别名将失去可用线路：' + data.aliases.map(item => item.name).join('、'));
      }
      throw new Error(errors[data.error] || '操作失败，请检查输入或稍后重试。');
    }
    return data;
  }

  async function run(task) {
    if (busy) return;
    busy = true;
    feedback = '';
    error = '';
    try { await task(); }
    catch (failure) { error = failure.message; }
    finally { busy = false; }
  }

  async function refresh() {
    [providers, channels, aliases] = await Promise.all([api('providers'), api('channels'), api('aliases')]);
    await refreshModels();
  }

  async function refreshModels() {
    const allModels = [];
    for (const item of channels) allModels.push(...await api('channels/' + item.id + '/models'));
    models = allModels;
  }

  async function openAlias(item) {
    const path = 'aliases/' + item.id;
    const [current, draft, history] = await Promise.all([
      api(path), api(path + '/simulate'), api(path + '/revisions')
    ]);
    alias = current;
    routes = draft;
    revisions = history;
  }

  function submit(event, task) {
    event.preventDefault();
    const form = event.currentTarget;
    const data = Object.fromEntries(new FormData(form));
    void run(async () => { await task(data); form.reset(); });
  }

  async function create(path, data) {
    await api(path, 'POST', data);
    await refresh();
  }

  function bounds(data) {
    const capabilities = {};
    for (const key of ['input_token_bound', 'output_token_bound']) {
      if (data[key]) capabilities[key] = Number(data[key]);
    }
    return capabilities;
  }

  async function addModel(data) {
    await create('channels/' + channel.id + '/models', { upstream_model: data.upstream_model, capabilities: bounds(data) });
  }

  async function saveBounds(model, data) {
    await api('channel-models/' + model.id + '/token-bounds', 'PUT', bounds(data));
    await refreshModels();
    feedback = '上界已保存，请重新发布引用该模型的别名。';
  }

  async function channelAction(action) {
    const path = 'channels/' + channel.id;
    const result = await api(action === 'delete' ? path : path + '/' + action,
      action === 'delete' ? 'DELETE' : 'POST');
    if (action === 'test') feedback = result.ok ? '探测通过' : '探测失败（' + result.error + '）';
    channel = action === 'delete' ? null : await api(path);
    references = null;
    await refresh();
  }

  async function updateChannel(data) {
    if (!data.secret) delete data.secret;
    if (data.protocol === channel.protocol) delete data.protocol;
    channel = await api('channels/' + channel.id, 'PATCH', data);
    references = null;
    await refresh();
  }

  async function saveRoutes() {
    const payload = routes.map(({ channel_model_id, priority, weight }) => ({ channel_model_id, priority, weight }));
    await api('aliases/' + alias.id + '/routes', 'PUT', { routes: payload });
    await openAlias(alias);
    feedback = '草稿已保存';
  }

  async function aliasAction(action, body) {
    await api('aliases/' + alias.id + '/' + action, 'POST', body);
    await refresh();
    await openAlias(alias);
  }

  onMount(() => { void run(refresh); });
</script>

<Operations bind:this={operations} {api} {aliases} />
<Jobs {api} {channels} />
<div class="catalog" aria-busy={busy}>
  <h2>渠道与模型别名</h2>
  {#if error}<p role="alert">{error}</p>{/if}
  {#if feedback}<p role="status">{feedback}</p>{/if}
  <fieldset disabled={busy}>
    <legend>渠道</legend>
    {#if canWrite}
      <form onsubmit={(event) => submit(event, (data) => create('providers', data))}>
        <label>供应商名称<input name="name" required maxlength="100"></label>
        <button>新增供应商</button>
      </form>
      <form onsubmit={(event) => submit(event, (data) => create('channels', data))}>
        <label>供应商<select name="provider_id" required>
          <option value="">选择供应商</option>
          {#each providers as item (item.id)}<option value={item.id}>{item.name}</option>{/each}
        </select></label>
        <label>协议<select name="protocol">
          {#each Object.entries(protocols) as [value, label]}<option {value}>{label}</option>{/each}
        </select></label>
        <label>渠道名称<input name="name" required maxlength="100"></label>
        <label>上游地址<input name="base_url" type="url" required maxlength="512"></label>
        <label>上游密钥<input name="secret" type="password" autocomplete="off" required></label>
        <button>新增渠道</button>
      </form>
    {/if}
    <ul>
      {#each channels as item (item.id)}
        <li><button onclick={() => { channel = item; references = null; }}>{item.name}</button> {states[item.status]}</li>
      {:else}
        <li>暂无渠道</li>
      {/each}
    </ul>
    {#if channel}
      <h3>{channel.name}</h3>
      <p>{protocols[channel.protocol]} · {channel.base_url} · {states[channel.status]}</p>
      {#key channel.base_url + channel.name + channel.config_version}
        {#if canWrite}
          <form onsubmit={(event) => submit(event, updateChannel)}>
            <label>协议<select name="protocol" value={channel.protocol}>
              {#each Object.entries(protocols) as [value, label]}<option {value}>{label}</option>{/each}
            </select></label>
            <label>渠道名称<input name="name" value={channel.name} required></label>
            <label>上游地址<input name="base_url" type="url" value={channel.base_url} required></label>
            <label>新密钥<input name="secret" type="password" autocomplete="off"></label>
            <label>计费模式<select name="billing_mode" value={channel.billing_mode}>
              <option value="metered">按量</option><option value="subscription">订阅</option>
            </select></label>
            <button>保存渠道</button>
          </form>
        {/if}
      {/key}
      {#if canWrite}
        <div class="actions">
          <button onclick={() => run(() => channelAction('test'))}>探测连通性</button>
          <button disabled={channel.config_version !== channel.verified_version || channel.status === 'active'}
            onclick={() => run(() => channelAction('activate'))}>启用</button>
          {#if channel.status !== 'disabled'}
            <button onclick={() => run(async () => { references = await api('channels/' + channel.id + '/references'); })}>检查停用影响</button>
          {/if}
          {#if channel.status === 'pending' && !channel.ever_activated}
            <button onclick={() => run(() => channelAction('delete'))}>删除待验证渠道</button>
          {/if}
        </div>
        {#if references}
          <p>{references.length ? '当前发布引用：' + references.map(item => item.name).join('、') : '当前没有发布引用'}</p>
          <button onclick={() => run(() => channelAction('disable'))}>确认停用</button>
        {/if}
        <form onsubmit={(event) => submit(event, addModel)}>
          <label>上游模型名<input name="upstream_model" required maxlength="200"></label>
          <label>可信输入上界<input type="number" name="input_token_bound" min="1" max="1000000000"></label>
          <label>默认输出上界<input type="number" name="output_token_bound" min="1" max="1000000000"></label>
          <button>添加模型</button>
        </form>
      {/if}
      <ul>
        {#each models.filter(model => model.channel_id === channel.id) as model (model.id)}
          <li>{model.upstream_model}
            {#if canWrite}
              <details>
                <summary>模型 Token 上界</summary>
                <form onsubmit={(event) => submit(event, data => saveBounds(model, data))}>
                  <label>可信输入上界<input type="number" name="input_token_bound" min="1" max="1000000000" value={model.capabilities.input_token_bound ?? ''}></label>
                  <label>默认输出上界<input type="number" name="output_token_bound" min="1" max="1000000000" value={model.capabilities.output_token_bound ?? ''}></label>
                  <button>保存上界</button>
                </form>
              </details>
            {/if}
          </li>
        {/each}
      </ul>
    {/if}
  </fieldset>

  <fieldset disabled={busy}>
    <legend>模型别名</legend>
    {#if canWrite}
      <form onsubmit={(event) => submit(event, (data) => create('aliases', data))}>
        <label>别名<input name="name" required maxlength="100" pattern="[A-Za-z0-9][A-Za-z0-9_.\-]*"></label>
        <button>新增别名</button>
      </form>
    {/if}
    <ul>
      {#each aliases as item (item.id)}
        <li><button onclick={() => run(() => openAlias(item))}>{item.name}</button> {item.published ? '已发布' : '未发布'}</li>
      {:else}
        <li>暂无别名</li>
      {/each}
    </ul>
    {#if alias}
      <h3>{alias.name} 的草稿线路</h3>
      {#each routes as route, index (route.channel_model_id)}
        <div class="actions">
          <span>{route.upstream_model || models.find(model => model.id === route.channel_model_id)?.upstream_model}</span>
          <span>{route.eligible === undefined ? '未保存' : route.eligible ? '可用' : route.excluded_reason === 'circuit_open' ? '熔断中' : '不可用'}</span>
          <label>优先级<input type="number" min="0" bind:value={route.priority} disabled={!canWrite}></label>
          <label>权重<input type="number" min="1" bind:value={route.weight} disabled={!canWrite}></label>
          {#if canWrite}<button onclick={() => { routes = routes.filter((_, i) => i !== index); }}>移除</button>{/if}
        </div>
      {/each}
      {#if canWrite}
        <form onsubmit={(event) => submit(event, async (data) => {
          routes = [...routes, { channel_model_id: data.channel_model_id, priority: 0, weight: 1 }];
        })}>
          <label>候选模型<select name="channel_model_id" required>
            <option value="">选择模型</option>
            {#each models.filter(model => !routes.some(route => route.channel_model_id === model.id)) as model (model.id)}
              <option value={model.id}>{channels.find(item => item.id === model.channel_id)?.name} / {model.upstream_model}</option>
            {/each}
          </select></label>
          <button>添加线路</button>
        </form>
        <div class="actions">
          <button onclick={() => run(saveRoutes)}>保存草稿</button>
          <button onclick={() => run(() => aliasAction('publish'))}>发布已保存草稿</button>
          {#if alias.published}<button onclick={() => run(() => aliasAction('disable'))}>停用别名</button>{/if}
        </div>
      {/if}
      {#if revisions.length}
        <h3>发布修订</h3>
        <ul>
          {#each revisions as revision (revision.revision)}
            <li>修订 {revision.revision} · {revision.candidates.map(item => item.upstream_model).join('、')}
              {#if revision.source_revision}（回滚自修订 {revision.source_revision}）{/if}
              {#if canWrite && revision.revision !== alias.current_revision}
                <button onclick={() => {
                  if (confirm('将修订 ' + revision.revision + ' 中当前可用的线路发布为新修订？草稿保持不变。'))
                    void run(() => aliasAction('rollback', { revision: revision.revision }));
                }}>回滚并发布</button>
              {/if}
            </li>
          {/each}
        </ul>
      {/if}
    {/if}
  </fieldset>
  <Pricing onReconciled={() => operations.reload()} {api} {canWrite} {channels} {models} {aliases} {refresh} />
  <AccessKeys {api} {aliases} {canWrite} />
</div>

<style>
  .catalog { max-width: 1000px; margin-bottom: 24px; }
  fieldset { min-width: 0; margin: 12px 0; padding: 16px; border: 1px solid #e2e8f0; border-radius: 10px; background: white; }
  legend { font-weight: 650; }
  form, .actions { display: flex; flex-wrap: wrap; gap: 10px; align-items: end; margin-block: 10px; }
  label { display: grid; gap: 4px; }
  input, select, button { box-sizing: border-box; max-width: 100%; border: 1px solid #94a3b8; border-radius: 6px; padding: 6px 10px; font: inherit; }
  input[type=number] { width: 95px; }
  button { background: #eff6ff; color: #1d4ed8; cursor: pointer; }
  button:disabled { opacity: .5; cursor: default; }
  ul { padding-left: 20px; }
  li { margin-bottom: 5px; }
  [role=alert] { color: #991b1b; }
</style>
