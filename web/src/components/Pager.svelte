<script>
  import { ChevronLeft, ChevronRight } from '@lucide/svelte';

  let { page = 1, pageSize = 25, total = 0, onChange = () => {} } = $props();

  let pages = $derived(Math.max(1, Math.ceil(total / pageSize)));
</script>

{#if total > 0}
  <div class="pager">
    <span class="record-count">共 {total} 条 · 第 {page} / {pages} 页</span>
    <div class="actions">
      <button class="icon-button" aria-label="上一页" disabled={page <= 1} onclick={() => onChange(page - 1)}>
        <ChevronLeft size={16} />
      </button>
      <button class="icon-button" aria-label="下一页" disabled={page >= pages} onclick={() => onChange(page + 1)}>
        <ChevronRight size={16} />
      </button>
    </div>
  </div>
{/if}
