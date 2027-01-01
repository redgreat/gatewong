<script>
  import { CheckCircle2, CircleAlert, X } from '@lucide/svelte';
  import { toasts, dismissToast } from '../toast.js';
</script>

<div class="toast-stack" aria-live="polite" aria-atomic="false">
  {#each $toasts as item (item.id)}
    <div class={['toast-item', { 'error': item.kind === 'error' }]} role={item.kind === 'error' ? 'alert' : 'status'}>
      <span class="toast-icon">
        {#if item.kind === 'error'}<CircleAlert size={17} />{:else}<CheckCircle2 size={17} />{/if}
      </span>
      <span class="toast-text">{item.message}</span>
      <button class="toast-close" aria-label="关闭提示" onclick={() => dismissToast(item.id)}>
        <X size={15} />
      </button>
    </div>
  {/each}
</div>

<style>
  .toast-stack {
    position: fixed;
    right: 24px;
    bottom: 24px;
    z-index: 80;
    display: flex;
    flex-direction: column;
    align-items: flex-end;
    gap: 10px;
    pointer-events: none;
  }
  .toast-item {
    pointer-events: auto;
    display: grid;
    grid-template-columns: 20px minmax(0, 1fr) 26px;
    align-items: center;
    gap: 10px;
    width: min(400px, calc(100vw - 48px));
    min-height: 48px;
    padding: 10px 8px 10px 14px;
    color: var(--text);
    background: var(--surface-raised);
    border: 1px solid var(--border);
    border-left: 3px solid var(--success);
    border-radius: 11px;
    box-shadow: 0 16px 42px rgba(0, 0, 0, .3);
    font-size: 13px;
    line-height: 1.45;
    animation: toastIn .18s ease;
  }
  .toast-item.error { border-left-color: var(--danger); }
  .toast-icon { display: inline-grid; place-items: center; color: var(--success); }
  .toast-item.error .toast-icon { color: var(--danger); }
  .toast-text { overflow-wrap: anywhere; }
  .toast-close {
    display: inline-grid;
    place-items: center;
    width: 26px;
    height: 26px;
    padding: 0;
    color: var(--text-muted);
    background: transparent;
    border: 0;
    box-shadow: none;
  }
  .toast-close:hover:not(:disabled) { color: var(--text); background: var(--surface-subtle); box-shadow: none; }
  @keyframes toastIn { from { opacity: 0; transform: translateY(8px); } }
  @media (prefers-reduced-motion: reduce) {
    .toast-item { animation: none; }
  }
</style>
