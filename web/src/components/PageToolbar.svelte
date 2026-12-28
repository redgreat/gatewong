<script>
  // 页头工具栏：标题、副标题、右侧操作，以及可换行的筛选栏。与 ai-gateway-ui 的 PageToolbar 对应。
  let { title = '', subtitle = '', children } = $props();
</script>

<section class="page-toolbar">
  <div class="toolbar-main">
    <div class="toolbar-left">
      <h2 class="toolbar-title">{title}</h2>
      {#if subtitle}<span class="toolbar-subtitle">{subtitle}</span>{/if}
    </div>
    {#if children?.right}
      <div class="toolbar-right">{@render children.right()}</div>
    {/if}
  </div>
  {#if children?.filters}
    <div class="toolbar-filters">{@render children.filters()}</div>
  {/if}
</section>
