<script>
  import { onMount } from 'svelte';
  import Catalog from './components/Catalog.svelte';
  import AdminSession from './components/AdminSession.svelte';
  import { Activity, RefreshCw } from '@lucide/svelte';

  let account = $state(null);
  let status = $state('检查中');
  let checking = $state(false);

  async function refresh() {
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

  onMount(() => { void refresh(); });
</script>

<div class="layout" class:solo={!account}>
  {#if account}
    <aside>
      <strong>GateWong</strong>
      <a href="/admin/" aria-current="page"><Activity size={18} /> 服务状态</a>
      <a href="#operations">运营概览与日志</a>
    </aside>
  {/if}
  <main>
    <h1>服务状态</h1>
    <AdminSession bind:account />
    {#if account}
      <Catalog {account} />
      <section aria-label="网关就绪状态">
        <div>
          <h2>网关就绪状态</h2>
          <p role="status">{status}</p>
        </div>
        <button onclick={refresh} disabled={checking}><RefreshCw size={16} /> 刷新</button>
      </section>
    {/if}
  </main>
</div>

<style>
  /* 主题变量与 mergewong 的浅色主题保持一致 */
  :global(:root) {
    --bg: #f4f7fb;
    --sidebar: #ffffff;
    --surface: #ffffff;
    --surface-subtle: #f7f9fc;
    --border: #dbe3ef;
    --text: #182234;
    --text-secondary: #56657a;
    --text-muted: #8491a4;
    --primary: #315fda;
    --primary-soft: rgba(49, 95, 218, .09);
    --primary-glow: rgba(49, 95, 218, .22);
    --primary-grad: linear-gradient(135deg, #4a74e8 0%, #2f55c8 100%);
    --primary-grad-hover: linear-gradient(135deg, #5480f0 0%, #3a5fd6 100%);
    --success: #168866;
    --danger: #d44957;
    --shadow: 0 14px 36px rgba(29, 48, 79, .08);
    --shadow-sm: 0 2px 8px rgba(29, 48, 79, .06);
  }
  :global(body) {
    margin: 0;
    background: var(--bg);
    color: var(--text);
    font: 16px Inter, "Segoe UI", "PingFang SC", "Microsoft YaHei", system-ui, sans-serif;
  }
  .layout { min-height: 100vh; display: grid; grid-template-columns: 220px minmax(0, 1fr); }
  .layout.solo { display: block; }
  .layout.solo main { padding: 0; }
  .layout.solo h1 { display: none; }
  aside { background: var(--sidebar); padding: 24px; border-right: 1px solid var(--border); }
  aside strong { font-size: 22px; color: var(--text); }
  a, button { display: inline-flex; align-items: center; gap: 8px; }
  a { margin-top: 24px; padding: 10px; border-radius: 8px; background: var(--primary-soft); color: var(--primary); text-decoration: none; }
  main { padding: clamp(20px, 5vw, 56px); }
  h1 { margin: 0 0 24px; font-size: 28px; color: var(--text); }
  section { display: flex; justify-content: space-between; align-items: center; gap: 16px; max-width: 720px; padding: 24px; background: var(--surface); border: 1px solid var(--border); border-radius: 14px; box-shadow: var(--shadow-sm); }
  h2 { margin: 0; font-size: 18px; }
  p { margin: 12px 0 0; }
  button { padding: 8px 12px; border: 1px solid var(--primary); border-radius: 8px; background: var(--surface); color: var(--primary); font: inherit; cursor: pointer; }
  button:disabled { opacity: .6; cursor: wait; }
  @media (max-width: 620px) {
    .layout { display: block; }
    aside { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px; }
    a { margin-top: 0; }
  }
</style>
