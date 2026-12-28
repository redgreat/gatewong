<script>
  import {
    BarChart3,
    Cable,
    GitBranch,
    KeyRound,
    ListChecks,
    PanelLeftClose,
    PanelLeftOpen,
    ReceiptText,
    ScrollText,
    Tags
  } from '@lucide/svelte';

  let { view = $bindable('dashboard'), collapsed = $bindable(false), role = 'viewer' } = $props();

  // 菜单顺序与分组参照 ai-gateway-ui：概览、目录、路由、价格、密钥、日志、对账、报表。
  const items = [
    { id: 'dashboard', label: '概览', icon: BarChart3 },
    { id: 'channels', label: '渠道管理', icon: Cable },
    { id: 'routing', label: '模型与路由', icon: GitBranch },
    { id: 'pricing', label: '价格策略', icon: Tags },
    { id: 'keys', label: '访问密钥', icon: KeyRound },
    { id: 'logs', label: '调用日志', icon: ScrollText },
    { id: 'reconcile', label: '账单对账', icon: ReceiptText },
    { id: 'jobs', label: '运营日报', icon: ListChecks }
  ];

  function navigate(id) {
    view = id;
    if (typeof history !== 'undefined') history.replaceState(null, '', `#/${id}`);
  }
</script>

<aside class="sidebar" class:collapsed>
  <div class="brand-block">
    <div class="brand-row">
      <div class="brand">
        <span class="brand-mark">GW</span>
        <span class="brand-name">网关王</span>
      </div>
      <button
        class="icon-button sidebar-toggle"
        aria-label={collapsed ? '展开侧栏' : '收起侧栏'}
        title={collapsed ? '展开侧栏' : '收起侧栏'}
        onclick={() => (collapsed = !collapsed)}
      >
        {#if collapsed}<PanelLeftOpen size={18} />{:else}<PanelLeftClose size={18} />{/if}
      </button>
    </div>
  </div>

  <nav class="menu">
    {#each items as item}
      <button
        class:active={view === item.id}
        aria-label={item.label}
        title={item.label}
        onclick={() => navigate(item.id)}
      >
        <span class="menu-icon"><item.icon size={18} /></span>
        <span class="menu-text">{item.label}</span>
      </button>
    {/each}
  </nav>

  <div class="sidebar-footer">
    <span class="sidebar-copyright">{role === 'admin' ? '管理员' : '只读'} · © {new Date().getFullYear()} wangcw</span>
  </div>
</aside>
