<script>
  // 页头：标题与右侧操作同处一个卡片，下方是筛选行。
  // 命名 snippet 在 Svelte 5 中直接作为 props 传入。
  let { title = '', right, filters } = $props();
</script>

<section class="page-toolbar">
  <div class="toolbar-main">
    <div class="toolbar-left">
      <h2 class="toolbar-title">{title}</h2>
    </div>
    {#if right}
      <div class="toolbar-right">{@render right()}</div>
    {/if}
  </div>
  {#if filters}
    <div class="toolbar-filters">{@render filters()}</div>
  {/if}
</section>
