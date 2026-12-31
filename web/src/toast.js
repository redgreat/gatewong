// 轻量全局提示：操作结果统一从右下角浮出，不再依赖各页面顶部插入横幅。
import { writable } from 'svelte/store';

let seq = 0;
export const toasts = writable([]);

export function dismissToast(id) {
  toasts.update((list) => list.filter((item) => item.id !== id));
}

export function notify(message, kind = 'info', duration = 3600) {
  if (!message) return;
  const id = ++seq;
  // 最多同时保留 3 条，避免连续操作时堆满屏幕。
  toasts.update((list) => [...list.slice(-2), { id, message, kind }]);
  if (typeof window !== 'undefined') {
    window.setTimeout(() => dismissToast(id), duration);
  }
}
