<script>
  // 统一的空状态与错误提示，避免各页面各写一套。
  let { kind = 'empty', text = '', detail = '' } = $props();
</script>

{#if kind === 'error'}
  <div class="error-detail">
    <p>{text || '加载失败，请稍后重试。'}</p>
    {#if detail}<p>{detail}</p>{/if}
  </div>
{:else}
  <div class="empty-state">
    <p>{text || '暂无数据'}</p>
  </div>
{/if}
