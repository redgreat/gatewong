<script>
  // 页头：标题、副标题与查询条件同处一个卡片，右侧是主操作按钮。
  // 对应 ai-gateway-ui 的 PageToolbar：标题行 + 筛选行 + 右侧操作。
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
