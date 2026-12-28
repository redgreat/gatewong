<script>
  import { onMount } from 'svelte';
  import Sidebar from './components/Sidebar.svelte';
  import Topbar from './components/Topbar.svelte';
  import AdminSession from './components/AdminSession.svelte';
  import DashboardPage from './pages/DashboardPage.svelte';
  import ChannelsPage from './pages/ChannelsPage.svelte';
  import RoutingPage from './pages/RoutingPage.svelte';
  import PricingPage from './pages/PricingPage.svelte';
  import KeysPage from './pages/KeysPage.svelte';
  import CallLogsPage from './pages/CallLogsPage.svelte';
  import ReconcilePage from './pages/ReconcilePage.svelte';
  import JobsPage from './pages/JobsPage.svelte';
  import { setCsrf, get } from './api.js';

  // 布局壳：左侧菜单切换视图，顶部显示状态与账户；未登录时全屏登录页。
  const validViews = ['dashboard', 'channels', 'routing', 'pricing', 'keys', 'logs', 'reconcile', 'jobs'];

  let account = $state(null);
  let status = $state('检查中');
  let checking = $state(false);
  let signingOut = $state(false);
  let view = $state(initialView());
  let collapsed = $state(typeof localStorage !== 'undefined' && localStorage.getItem('gw-sidebar') === 'collapsed');

  // 目录数据由渠道页与路由页共同维护，价格页与对账页复用。
  let channels = $state([]);
  let models = $state([]);
  let aliases = $state([]);

  function initialView() {
    const hash = typeof location !== 'undefined' ? location.hash.replace(/^#\/?/, '') : '';
    return validViews.includes(hash) ? hash : 'dashboard';
  }

  function syncHash(next) {
    if (typeof history !== 'undefined') history.replaceState(null, '', '#/' + next);
  }

  $effect(() => {
    if (typeof localStorage !== 'undefined') {
      localStorage.setItem('gw-sidebar', collapsed ? 'collapsed' : 'expanded');
    }
  });

  async function refreshStatus() {
    checking = true;
    try {
      const response = await fetch('/ready', { cache: 'no-store' });
      status = response.ok ? '已就绪' : '未就绪';
    } catch {
      status = '无法连接';
    } finally {
      checking = false;
    }
  }

  async function loadCatalog() {
    try {
      [channels, aliases] = await Promise.all([get('channels'), get('aliases')]);
      const all = [];
      for (const item of channels) all.push(...(await get('channels/' + item.id + '/models')));
      models = all;
    } catch {
      // 目录加载失败不阻塞页面；各页面会自行展示错误。
    }
  }

  async function signOut() {
    if (!account) return;
    signingOut = true;
    try {
      await fetch('/api/admin/logout', {
        method: 'POST',
        headers: { 'X-CSRF-Token': account.csrf_token }
      });
      account = null;
      setCsrf('');
    } finally {
      signingOut = false;
    }
  }

  function onAccountChange(next) {
    account = next;
    setCsrf(next?.csrf_token ?? '');
    if (next) void loadCatalog();
  }

  onMount(() => {
    // 与 mergewong 一致：默认深色，记住用户选择。
    try {
      const saved = localStorage.getItem('gw-theme');
      if (saved) document.documentElement.dataset.theme = saved;
    } catch {
      // 隐私模式下读取失败时使用默认深色。
    }
    void refreshStatus();
  });
</script>

{#if account}
  <div class="layout">
    <Sidebar bind:view bind:collapsed role={account.role} />
    <div class="content">
      <Topbar
        {account}
        {status}
        {checking}
        onRefresh={refreshStatus}
        onSignOut={signOut}
        pending={signingOut}
      />
      <div class="page-body">
        {#if view === 'dashboard'}
          <DashboardPage {aliases} />
        {:else if view === 'channels'}
          <ChannelsPage canWrite={account.role === 'admin'} onCatalogChange={loadCatalog} />
        {:else if view === 'routing'}
          <RoutingPage canWrite={account.role === 'admin'} onCatalogChange={loadCatalog} />
        {:else if view === 'pricing'}
          <PricingPage canWrite={account.role === 'admin'} {channels} {models} {aliases} onCatalogChange={loadCatalog} />
        {:else if view === 'keys'}
          <KeysPage {aliases} canWrite={account.role === 'admin'} />
        {:else if view === 'logs'}
          <CallLogsPage {aliases} />
        {:else if view === 'reconcile'}
          <ReconcilePage canWrite={account.role === 'admin'} {models} />
        {:else if view === 'jobs'}
          <JobsPage {channels} />
        {/if}
      </div>
    </div>
  </div>
{:else}
  <AdminSession account={null} onAccountChange={onAccountChange} />
{/if}

<style>
  .content { flex: 1; min-width: 0; display: flex; flex-direction: column; }
  .content > .page-body { flex: 1; padding-bottom: 40px; }
</style>
