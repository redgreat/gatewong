<script>
  import { ChevronLeft, ChevronRight } from '@lucide/svelte';

  // 分页条：钉在列表右下角。总数未知时只给「下一页」，点过翻页后再显示总页码。
  let { page = 1, pageSize = 10, total = null, hasMore = true, onChange = () => {} } = $props();

  let pages = $derived(total === null ? null : Math.max(1, Math.ceil(total / pageSize)));
  let canNext = $derived(total === null ? hasMore : page < pages);
</script>

<div class="pager">
  {#if total !== null}
    <span class="record-count">共 {total} 条 · 第 {page} / {pages} 页</span>
  {/if}
  <div class="actions">
    <button class="icon-button" aria-label="上一页" disabled={page <= 1} onclick={() => onChange(page - 1)}>
      <ChevronLeft size={16} />
    </button>
    <button class="icon-button" aria-label="下一页" disabled={!canNext} onclick={() => onChange(page + 1)}>
      <ChevronRight size={16} />
    </button>
  </div>
</div>

<style>
  .pager { display: flex; align-items: center; justify-content: flex-end; gap: 14px; padding: 14px 20px; border-top: 1px solid var(--border-soft); }
  .actions { display: flex; align-items: center; gap: 8px; }
</style>
