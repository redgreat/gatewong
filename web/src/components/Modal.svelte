<script>
  import { X } from '@lucide/svelte';

  let { open = false, title = '', wide = false, onClose = () => {}, children } = $props();
  let modalEl = $state(null);

  // 打开时锁定页面滚动，关闭或销毁时恢复。
  $effect(() => {
    if (!open) return;
    const previous = document.body.style.overflow;
    document.body.style.overflow = 'hidden';
    return () => {
      document.body.style.overflow = previous;
    };
  });

  // 打开后聚焦首个输入控件，关闭时把焦点还给触发按钮。
  $effect(() => {
    if (!open || !modalEl) return;
    const previous = document.activeElement;
    const target =
      modalEl.querySelector('input:not([type="hidden"]):not([disabled]), select:not([disabled]), textarea:not([disabled])') ??
      modalEl.querySelector('button');
    target?.focus?.();
    return () => {
      if (previous instanceof HTMLElement) previous.focus?.();
    };
  });

  function onKeydown(event) {
    if (open && event.key === 'Escape') {
      event.preventDefault();
      onClose();
    }
  }
</script>

<svelte:window onkeydown={onKeydown} />

{#if open}
  <!-- svelte-ignore a11y_click_events_have_key_events a11y_interactive_supports_focus -->
  <div
    class="modal-layer"
    role="dialog"
    aria-modal="true"
    aria-label={title}
    onclick={(event) => event.target === event.currentTarget && onClose()}
  >
    <div class={wide ? 'modal wide' : 'modal'} bind:this={modalEl}>
      <div class="modal-header">
        <h2>{title}</h2>
        <button class="icon-button" aria-label="关闭" onclick={onClose}><X size={17} /></button>
      </div>
      {#if children}{@render children()}{/if}
    </div>
  </div>
{/if}

<style>
  .modal.wide { width: min(760px, 94vw); }
  .modal-header h2 { margin: 0; font-size: 17px; color: var(--text); }
  .modal-header { align-items: center; }
  .modal-layer { animation: modalFade .14s ease; }
  @keyframes modalFade { from { opacity: 0; } }
</style>
