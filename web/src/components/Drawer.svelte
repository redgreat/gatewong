<script>
  import { X } from '@lucide/svelte';

  // 右侧详情抽屉：从右滑出，用于查看单条记录的完整信息，不离开当前列表。
  let { open = false, title = '', onClose = () => {}, children } = $props();
</script>

{#if open}
  <div class="drawer-layer" role="dialog" aria-modal="true" aria-label={title} onclick={(e) => e.target === e.currentTarget && onClose()}>
    <aside class="drawer">
      <header class="drawer-head">
        <h2>{title}</h2>
        <button class="icon-button" aria-label="关闭" onclick={onClose}><X size={17} /></button>
      </header>
      <div class="drawer-body">
        {#if children?.default}{@render children.default()}{/if}
      </div>
    </aside>
  </div>
{/if}

<style>
  .drawer-layer {
    position: fixed;
    inset: 0;
    z-index: 40;
    display: flex;
    justify-content: flex-end;
    background: var(--modal-scrim, rgba(3, 8, 15, .56));
    animation: fadeIn .16s ease;
  }
  .drawer {
    width: min(560px, 94vw);
    height: 100%;
    display: flex;
    flex-direction: column;
    background: var(--surface);
    border-left: 1px solid var(--border);
    box-shadow: var(--shadow);
    animation: slideIn .22s ease;
  }
  .drawer-head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    padding: 16px 20px;
    border-bottom: 1px solid var(--border-soft);
  }
  .drawer-head h2 { margin: 0; font-size: 16px; color: var(--text); }
  .drawer-body { flex: 1; overflow-y: auto; padding: 18px 20px 28px; }
  @keyframes fadeIn { from { opacity: 0; } }
  @keyframes slideIn { from { transform: translateX(24px); opacity: .6; } }
</style>
