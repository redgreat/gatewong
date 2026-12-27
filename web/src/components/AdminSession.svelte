<script>
  import { onMount } from 'svelte';

  let { account = $bindable(null) } = $props();
  let loginname = $state('');
  let password = $state('');
  let pending = $state(true);
  let error = $state('');

  async function loadSession() {
    try {
      const response = await fetch('/api/admin/session', { cache: 'no-store' });
      if (response.ok) account = await response.json();
      else if (response.status !== 401) error = message(response.status, 'session');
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
      if (response.ok) await loadSession();
      else error = message(response.status, 'login');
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
      if (response.ok || response.status === 401) account = null;
      else error = message(response.status, 'logout');
    } catch {
      error = '无法连接管理接口。';
    } finally {
      pending = false;
    }
  }

  onMount(() => { void loadSession(); });
</script>

<section aria-label="管理会话">
  {#if account}
    <div class="account">
      <div>
        <strong>{account.username}</strong>
        <span>{account.role === 'admin' ? '管理员' : '只读'}</span>
      </div>
      <button onclick={signOut} disabled={pending}>退出登录</button>
    </div>
  {:else}
    <h2>eadm 登录</h2>
    <form onsubmit={signIn}>
      <label>登录名 <input bind:value={loginname} autocomplete="username" required maxlength="50"></label>
      <label>密码 <input type="password" bind:value={password} autocomplete="current-password" required></label>
      <button type="submit" disabled={pending}>登录</button>
    </form>
  {/if}
  {#if error}<p role="alert">{error}</p>{/if}
</section>

<style>
  section { max-width: 720px; margin-bottom: 20px; padding: 24px; border: 1px solid #e2e8f0; border-radius: 12px; background: white; }
  h2 { margin: 0 0 14px; font-size: 18px; }
  form { display: flex; flex-wrap: wrap; align-items: end; gap: 14px; }
  label { display: grid; gap: 6px; }
  input, button { padding: 8px 12px; border-radius: 8px; font: inherit; }
  input { max-width: 100%; border: 1px solid #94a3b8; }
  button { border: 1px solid #2563eb; background: #2563eb; color: white; cursor: pointer; }
  button:disabled { opacity: .6; cursor: wait; }
  .account { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 12px; }
  span { margin-left: 10px; color: #475569; }
  p { margin: 12px 0 0; color: #991b1b; }
</style>
