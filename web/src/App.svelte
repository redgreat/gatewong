<script>
  import { onMount } from 'svelte';
  import Sidebar from './components/Sidebar.svelte';
  import Topbar from './components/Topbar.svelte';
  import AdminSession from './components/AdminSession.svelte';
  import Toast from './components/Toast.svelte';
  import DashboardPage from './pages/DashboardPage.svelte';
  import ChannelsPage from './pages/ChannelsPage.svelte';
  import RoutingPage from './pages/RoutingPage.svelte';
  import PricingPage from './pages/PricingPage.svelte';
  import KeysPage from './pages/KeysPage.svelte';
  import CallLogsPage from './pages/CallLogsPage.svelte';
  import ReconcilePage from './pages/ReconcilePage.svelte';
  import JobsPage from './pages/JobsPage.svelte';
  import { setCsrf, get, onUnauthorized } from './api.js';

  // 布局壳：左侧菜单切换视图，顶部显示状态与账户；未登录时全屏登录页。
  const validViews = ['dashboard', 'channels', 'routing', 'pricing', 'keys', 'logs', 'reconcile', 'jobs'];
  const viewTitles = {
    dashboard: '概览',
    channels: '渠道管理',
    routing: '模型与路由',
    pricing: '价格策略',
    keys: '访问密钥',
    logs: '调用日志',
    reconcile: '账单对账',
    jobs: '运营日报'
  };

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

  // 支持浏览器前进后退以及直接改地址栏 hash 切页。
  function syncFromHash() {
    view = initialView();
  }

  $effect(() => {
    if (typeof localStorage !== 'undefined') {
      localStorage.setItem('gw-sidebar', collapsed ? 'collapsed' : 'expanded');
    }
  });

  $effect(() => {
    if (typeof document !== 'undefined') {
      document.title = account ? `${viewTitles[view] ?? '管理台'} · 网关王` : '登录 · 网关王';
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

  // 渠道模型并行拉取，避免渠道多时串行等待。
  async function loadCatalog() {
    try {
      const [channelList, aliasList] = await Promise.all([get('channels'), get('aliases')]);
      const modelLists = await Promise.all(
        channelList.map((item) => get('channels/' + item.id + '/models'))
      );
      channels = channelList;
      aliases = aliasList;
      models = modelLists.flat();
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

  // 子页面已拉到最新目录时直接回填，只有缺数据时才整体重拉。
  function onCatalogChange(next) {
    if (next && Array.isArray(next.channels)) {
      channels = next.channels;
      if (Array.isArray(next.models)) models = next.models;
      if (Array.isArray(next.aliases)) aliases = next.aliases;
      return Promise.resolve();
    }
    return loadCatalog();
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
    // 任何管理接口返回 401 时退出到登录页，并保留提示。
    onUnauthorized(() => {
      account = null;
      setCsrf('');
    });
    void refreshStatus();
    window.addEventListener('hashchange', syncFromHash);
    window.addEventListener('popstate', syncFromHash);
    return () => {
      window.removeEventListener('hashchange', syncFromHash);
      window.removeEventListener('popstate', syncFromHash);
    };
  });
</script>

{#if account}
  <div class="layout">
    <Sidebar bind:view bind:collapsed />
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

<Toast />

<style>
  .content { flex: 1; min-width: 0; display: flex; flex-direction: column; }
  .content > .page-body { flex: 1; padding-bottom: 40px; }
</style>
