<script>
  import { Activity, ChevronDown, LogOut, Moon, RefreshCw, Sun } from '@lucide/svelte';

  let {
    account = null,
    status = '检查中',
    checking = false,
    onRefresh = () => {},
    onSignOut = () => {},
    pending = false
  } = $props();

  let menuOpen = $state(false);
  let theme = $state(typeof document !== 'undefined' ? document.documentElement.dataset.theme ?? 'dark' : 'dark');

  // 与 mergewong 一致：深色为默认，可切换到浅色并记住选择。
  function toggleTheme() {
    theme = theme === 'dark' ? 'light' : 'dark';
    document.documentElement.dataset.theme = theme;
    try {
      localStorage.setItem('gw-theme', theme);
    } catch {
      // 隐私模式下写入失败不影响使用。
    }
  }
</script>

<header class="topbar">
  <div class="topbar-search">
    <span class="topbar-search-input muted">
      <Activity size={16} />
      <span>{status}</span>
    </span>
  </div>

  <div class="top-actions">
    <button class="icon-button" aria-label="切换主题" title="切换主题" onclick={toggleTheme}>
      {#if theme === 'dark'}<Sun size={16} />{:else}<Moon size={16} />{/if}
    </button>
    <button class="icon-button" aria-label="刷新状态" title="刷新状态" onclick={onRefresh} disabled={checking}>
      <RefreshCw size={16} class={checking ? 'rotated' : ''} />
    </button>

    {#if account}
      <div class="account-menu">
        <button class="account-trigger" onclick={() => (menuOpen = !menuOpen)}>
          <span class="avatar">{account.username?.slice(0, 1) ?? 'U'}</span>
          <span class="account-copy">
            <strong>{account.username}</strong>
            <span>{account.role === 'admin' ? '管理员' : '只读'}</span>
          </span>
          <ChevronDown size={15} class={menuOpen ? 'rotated' : ''} />
        </button>
        {#if menuOpen}
          <div class="account-dropdown" role="menu">
            <div class="account-summary">
              <strong>{account.username}</strong>
              <span>{account.loginname} · {account.role === 'admin' ? '管理员' : '只读'}</span>
            </div>
            <button role="menuitem" onclick={() => { menuOpen = false; onSignOut(); }} disabled={pending}>
              <LogOut size={15} /> 退出登录
            </button>
          </div>
        {/if}
      </div>
    {/if}
  </div>
</header>
