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

<div class="layout">
  <aside>
    <strong>GateWong</strong>
    <a href="/admin/" aria-current="page"><Activity size={18} /> 服务状态</a>
    {#if account}<a href="#operations">运营概览与日志</a>{/if}
  </aside>
  <main>
    <h1>服务状态</h1>
    <AdminSession bind:account />
    {#if account}<Catalog {account} />{/if}
    <section aria-label="网关就绪状态">
      <div>
        <h2>网关就绪状态</h2>
        <p role="status">{status}</p>
      </div>
      <button onclick={refresh} disabled={checking}><RefreshCw size={16} /> 刷新</button>
    </section>
  </main>
</div>

<style>
  :global(body) { margin: 0; background: #f5f7fb; color: #1e293b; font: 16px system-ui, sans-serif; }
  .layout { min-height: 100vh; display: grid; grid-template-columns: 220px minmax(0, 1fr); }
  aside { background: white; padding: 24px; border-right: 1px solid #e2e8f0; }
  aside strong { font-size: 22px; }
  a, button { display: inline-flex; align-items: center; gap: 8px; }
  a { margin-top: 24px; padding: 10px; border-radius: 8px; background: #eff6ff; color: #1d4ed8; text-decoration: none; }
  main { padding: clamp(20px, 5vw, 56px); }
  h1 { margin: 0 0 24px; font-size: 28px; }
  section { display: flex; justify-content: space-between; align-items: center; gap: 16px; max-width: 720px; padding: 24px; background: white; border: 1px solid #e2e8f0; border-radius: 12px; }
  h2 { margin: 0; font-size: 18px; }
  p { margin: 12px 0 0; }
  button { padding: 8px 12px; border: 1px solid #3b82f6; border-radius: 8px; background: white; color: #1d4ed8; font: inherit; cursor: pointer; }
  button:disabled { opacity: .6; cursor: wait; }
  @media (max-width: 620px) {
    .layout { display: block; }
    aside { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px; }
    a { margin-top: 0; }
  }
</style>
