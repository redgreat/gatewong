<script>
  import { onMount } from 'svelte';
  import { Waypoints } from '@lucide/svelte';

  let { account = $bindable(null), onAccountChange } = $props();
  let loginname = $state('');
  let password = $state('');
  let pending = $state(true);
  let error = $state('');

  async function loadSession() {
    try {
      const response = await fetch('/api/admin/session', { cache: 'no-store' });
      if (response.ok) {
        account = await response.json();
        onAccountChange?.(account);
      } else if (response.status !== 401) {
        error = message(response.status, 'session');
      }
    } catch {
      error = '无法连接管理接口。';
    } finally {
      pending = false;
    }
  }

  function message(status, action) {
    if (status === 401 && action === 'login') return '登录名或密码无效。';
    if (status === 403 && action !== 'logout') return '此账号没有网关管理权限。';
    if (status === 503) return '登录服务暂不可用。';
    return action === 'logout' ? '退出失败，请刷新页面后重试。' : '登录失败，请重试。';
  }

  async function signIn(event) {
    event.preventDefault();
    pending = true;
    error = '';
    try {
      const response = await fetch('/api/admin/login', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ loginname, password })
      });
      if (response.ok) {
        await loadSession();
      } else {
        error = message(response.status, 'login');
      }
      if (response.ok && !account && !error) error = '浏览器未保留会话，请通过 HTTPS 打开管理台。';
    } catch {
      error = '无法连接管理接口。';
    } finally {
      password = '';
      pending = false;
    }
  }

  async function signOut() {
    pending = true;
    error = '';
    try {
      const response = await fetch('/api/admin/logout', {
        method: 'POST',
        headers: { 'X-CSRF-Token': account.csrf_token }
      });
      if (response.ok || response.status === 401) {
        account = null;
        onAccountChange?.(null);
      } else {
        error = message(response.status, 'logout');
      }
    } catch {
      error = '无法连接管理接口。';
    } finally {
      pending = false;
    }
  }

  onMount(() => { void loadSession(); });
</script>

{#if account}
  <section class="account-bar" aria-label="管理会话">
    <div class="account-id">
      <strong>{account.username}</strong>
      <span>{account.role === 'admin' ? '管理员' : '只读'}</span>
    </div>
    <button class="ghost-btn" onclick={signOut} disabled={pending}>退出登录</button>
    {#if error}<p role="alert">{error}</p>{/if}
  </section>
{:else if pending}
  <div class="login-screen">
    <p class="login-hint">正在检查会话…</p>
  </div>
{:else}
  <div class="login-screen">
    <div class="login-bg" aria-hidden="true">
      <div class="login-glow login-glow-a"></div>
      <div class="login-glow login-glow-b"></div>
    </div>

    <div class="login-card">
      <div class="login-brand">
        <span class="login-logo"><Waypoints size={24} /></span>
        <span class="login-title">GateWong 网关王</span>
      </div>
      <p class="login-sub">使用 eadm 账号登录管理台</p>

      <form class="login-form" onsubmit={signIn}>
        <label class="login-field">
          <span>登录名</span>
          <input bind:value={loginname} autocomplete="username" maxlength="50" placeholder="请输入登录名" required />
        </label>
        <label class="login-field">
          <span>密码</span>
          <input type="password" bind:value={password} autocomplete="current-password" placeholder="请输入密码" required />
        </label>
        {#if error}<p class="login-error" role="alert">{error}</p>{/if}
        <button class="login-btn" type="submit" disabled={pending || !loginname || !password}>
          {pending ? '登录中…' : '登 录'}
        </button>
      </form>

      <p class="login-footer">© {new Date().getFullYear()} wangcw</p>
    </div>
  </div>
{/if}

<style>
  /* 会话已建立时的账户条 */
  .account-bar {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    max-width: 720px;
    margin-bottom: 20px;
    padding: 18px 22px;
    border: 1px solid var(--border);
    border-radius: 14px;
    background: var(--surface);
    box-shadow: var(--shadow-sm);
  }
  .account-id { display: flex; align-items: baseline; gap: 10px; }
  .account-id strong { font-size: 16px; color: var(--text); }
  .account-id span { color: var(--text-secondary); font-size: 13px; }
  .account-bar p { flex-basis: 100%; margin: 0; color: var(--danger); font-size: 13px; }
  .ghost-btn {
    padding: 8px 14px;
    border: 1px solid var(--border);
    border-radius: 9px;
    background: transparent;
    color: var(--text-secondary);
    font: inherit;
    font-size: 13px;
    cursor: pointer;
    transition: border-color .16s ease, color .16s ease;
  }
  .ghost-btn:hover { border-color: var(--primary); color: var(--primary); }
  .ghost-btn:disabled { opacity: .6; cursor: wait; }

  /* 全屏登录页 */
  .login-screen {
    position: fixed;
    inset: 0;
    display: flex;
    align-items: center;
    justify-content: center;
    overflow: hidden;
    background: var(--bg);
    z-index: 10;
  }
  .login-hint { color: var(--text-muted); font-size: 14px; }

  .login-bg { position: absolute; inset: 0; pointer-events: none; }
  .login-glow {
    position: absolute;
    border-radius: 50%;
    filter: blur(100px);
    opacity: .35;
    animation: glowFloat 12s ease-in-out infinite alternate;
  }
  .login-glow-a { width: 480px; height: 480px; background: var(--primary); top: -120px; left: -100px; }
  .login-glow-b {
    width: 400px;
    height: 400px;
    background: var(--success);
    bottom: -100px;
    right: -80px;
    animation-delay: -6s;
  }
  @keyframes glowFloat {
    0% { transform: translate(0, 0) scale(1); }
    100% { transform: translate(40px, 30px) scale(1.08); }
  }

  .login-card {
    position: relative;
    z-index: 1;
    width: min(400px, calc(100vw - 48px));
    padding: 42px 36px 30px;
    background: color-mix(in srgb, var(--surface) 78%, transparent);
    border: 1px solid color-mix(in srgb, var(--border) 70%, transparent);
    border-radius: 18px;
    box-shadow: var(--shadow), inset 0 1px 0 rgba(255, 255, 255, .06);
    backdrop-filter: blur(18px) saturate(1.3);
    -webkit-backdrop-filter: blur(18px) saturate(1.3);
    animation: cardIn .3s ease;
  }
  @keyframes cardIn {
    from { opacity: 0; transform: translateY(16px) scale(.98); }
  }

  .login-brand { display: flex; align-items: center; justify-content: center; gap: 12px; }
  .login-logo {
    display: inline-grid;
    place-items: center;
    width: 42px;
    height: 42px;
    border-radius: 11px;
    background: var(--primary-soft);
    color: var(--primary);
    box-shadow: 0 0 0 1px color-mix(in srgb, var(--primary) 25%, transparent), 0 0 18px var(--primary-glow);
  }
  .login-title { font-size: clamp(18px, 5.4vw, 22px); font-weight: 720; letter-spacing: -.02em; color: var(--text); white-space: nowrap; }
  .login-sub { margin: 10px 0 0; text-align: center; color: var(--text-muted); font-size: 13px; }

  .login-form { display: flex; flex-direction: column; gap: 18px; margin-top: 28px; }
  .login-field { display: flex; flex-direction: column; gap: 7px; }
  .login-field span { color: var(--text-secondary); font-size: 13px; font-weight: 550; }
  .login-field input {
    min-height: 44px;
    padding-inline: 14px;
    border: 1px solid var(--border);
    border-radius: 10px;
    background: color-mix(in srgb, var(--surface-subtle) 70%, transparent);
    color: var(--text);
    font: inherit;
    transition: border-color .16s ease, box-shadow .16s ease, background .16s ease;
  }
  .login-field input::placeholder { color: var(--text-muted); }
  .login-field input:focus {
    outline: none;
    background: var(--surface);
    border-color: color-mix(in srgb, var(--primary) 70%, var(--border));
    box-shadow: 0 0 0 3px color-mix(in srgb, var(--primary) 18%, transparent);
  }

  .login-error {
    margin: 0;
    padding: 10px 12px;
    border-radius: 9px;
    background: color-mix(in srgb, var(--danger) 12%, transparent);
    color: var(--danger);
    font-size: 13px;
  }

  .login-btn {
    width: 100%;
    min-height: 44px;
    margin-top: 4px;
    border: none;
    border-radius: 10px;
    background: var(--primary-grad);
    color: #fff;
    font: inherit;
    font-size: 15px;
    letter-spacing: .04em;
    cursor: pointer;
    box-shadow: 0 10px 24px color-mix(in srgb, var(--primary) 28%, transparent);
    transition: background .16s ease;
  }
  .login-btn:hover:not(:disabled) { background: var(--primary-grad-hover); }
  .login-btn:disabled { opacity: .6; cursor: not-allowed; box-shadow: none; }

  .login-footer { margin: 24px 0 0; text-align: center; color: var(--text-muted); font-size: 12px; }
</style>
