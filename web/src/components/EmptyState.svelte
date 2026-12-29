<script>
  import { Inbox, TriangleAlert } from '@lucide/svelte';

  // 空状态与错误提示：居中显示，配一个图标，避免大片空白显得页面坏掉。
  let { kind = 'empty', text = '', detail = '' } = $props();
</script>

{#if kind === 'error'}
  <div class="state error">
    <span class="glyph"><TriangleAlert size={30} /></span>
    <p class="title">{text || '加载失败，请稍后重试。'}</p>
    {#if detail}<p class="detail">{detail}</p>{/if}
  </div>
{:else}
  <div class="state">
    <span class="glyph"><Inbox size={30} /></span>
    <p class="title">{text || '暂无数据'}</p>
  </div>
{/if}

<style>
  .state {
    display: flex;
    flex-direction: column;
    align-items: center;
    justify-content: center;
    gap: 12px;
    min-height: 320px;
    padding: 40px 20px;
    text-align: center;
  }
  .glyph {
    display: inline-grid;
    place-items: center;
    width: 62px;
    height: 62px;
    border-radius: 18px;
    color: var(--text-muted);
    background: var(--surface-subtle);
    border: 1px solid var(--border-soft);
  }
  .state.error .glyph {
    color: var(--danger);
    background: color-mix(in srgb, var(--danger) 10%, transparent);
    border-color: color-mix(in srgb, var(--danger) 24%, transparent);
  }
  .title { margin: 0; color: var(--text-secondary); font-size: 14px; }
  .detail { margin: 0; color: var(--text-muted); font-size: 12px; }
</style>
