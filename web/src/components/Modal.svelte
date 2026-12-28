<script>
  import { X } from '@lucide/svelte';

  let { open = false, title = '', wide = false, onClose = () => {}, children } = $props();
</script>

{#if open}
  <div class="modal-layer" role="dialog" aria-modal="true" aria-label={title}>
    <div class="modal" class:wide onclick={(event) => event.target === event.currentTarget && onClose()}>
      <div class="modal-header">
        <h2>{title}</h2>
        <button class="icon-button" aria-label="关闭" onclick={onClose}><X size={17} /></button>
      </div>
      {#if children?.default}{@render children.default()}{/if}
    </div>
  </div>
{/if}

<style>
  .modal.wide { width: min(760px, 94vw); }
</style>
