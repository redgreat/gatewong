<script>
  // 统一的卡片容器：标题区 + 工具条 + 内容，与 mergewong 的卡片风格一致。
  let { title = '', eyebrow = '', description = '', actions, children } = $props();
</script>

<section class="card">
  {#if title || eyebrow || description}
    <div class="card-header">
      <div>
        {#if eyebrow}<p class="section-eyebrow">{eyebrow}</p>{/if}
        {#if title}<h2>{title}</h2>{/if}
        {#if description}<p>{description}</p>{/if}
      </div>
      {#if actions}
        <div class="header-actions">{@render actions()}</div>
      {/if}
    </div>
  {/if}
  {#if children}{@render children()}{/if}
</section>
