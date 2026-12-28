<script>
  import { RotateCcw, Search } from '@lucide/svelte';

  // 列表页筛选栏：关键字 + 若干下拉/输入 + 查询与重置，与 ai-gateway-ui 的 QueryBar 对应。
  let { loading = false, onSearch = () => {}, onReset = () => {}, children } = $props();
</script>

<div class="query-bar">
  <div class="query-fields">{#if children?.default}{@render children.default()}{/if}</div>
  <div class="query-actions">
    <button class="ghost" onclick={onReset} disabled={loading}><RotateCcw size={14} /> 重置</button>
    <button onclick={onSearch} disabled={loading}><Search size={14} /> {loading ? '查询中…' : '查询'}</button>
  </div>
</div>
