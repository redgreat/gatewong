<script>
  import { RotateCcw, Search } from '@lucide/svelte';

  // 列表页筛选栏：若干下拉/输入 + 查询与重置，默认插槽放筛选字段。
  let { loading = false, onSearch = () => {}, onReset = () => {}, children } = $props();
</script>

<div class="query-bar">
  <div class="query-fields">{#if children}{@render children()}{/if}</div>
  <div class="query-actions">
    <button class="ghost" onclick={onReset} disabled={loading}><RotateCcw size={14} /> 重置</button>
    <button onclick={onSearch} disabled={loading}><Search size={14} /> {loading ? '查询中…' : '查询'}</button>
  </div>
</div>
