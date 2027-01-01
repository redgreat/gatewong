// 管理接口的统一封装：集中处理 CSRF、业务错误码与会话失效。
// 所有页面通过它访问 /api/admin，避免各处重复拼头和处理错误。

const ERRORS = {
  network: '无法连接管理接口，请检查网络后重试。',
  duplicate: '此名称或标识已存在。',
  invalid_payload: '提交的内容不合法，请检查后重试。',
  invalid_reference: '引用的对象不存在或已被删除。',
  invalid_alias: '别名不合法或尚未发布。',
  invalid_currency: '币种与已确认的币种不一致。',
  unsupported_protocol: '不支持的渠道协议。',
  unsupported_parameter: '上游协议不支持该参数。',
  unsupported_media_type: '请求格式不受支持。',
  body_too_large: '提交内容过大。',
  not_found: '对象不存在或已被删除。',
  channel_not_verified: '渠道尚未通过探测，不能启用。',
  channel_not_deletable: '渠道已被使用，不能删除。',
  channel_in_use: '停用后以下别名将失去可用线路。',
  no_eligible_routes: '没有可用的线路，无法发布。',
  stale_probe: '探测结果已过期，请重新探测。',
  correction_conflict: '该尝试已有不同的核对结果。',
  inactive_key: '密钥已失效，不能执行该操作。',
  csrf: '页面令牌已失效，请刷新页面后重试。',
  encryption_unavailable: '渠道密钥服务不可用，请稍后重试。',
  unavailable: '服务暂不可用，请稍后重试。',
  unauthenticated: '会话已过期，请重新登录。',
  forbidden: '此账号没有该操作权限。'
};

export class ApiError extends Error {
  constructor(status, code, payload) {
    super(ERRORS[code] || `操作失败（${status}）`);
    this.status = status;
    this.code = code;
    this.payload = payload;
  }
}

let csrfToken = '';
let unauthorizedHandler = null;

export function setCsrf(token) {
  csrfToken = token || '';
}

export function getCsrf() {
  return csrfToken;
}

// 会话失效时由外层切换到登录页，避免页面停在满屏报错。
export function onUnauthorized(handler) {
  unauthorizedHandler = handler;
}

// 默认管理池只有两个连接。限制单页突发请求，排队期间换会话的操作不能发出。
const waiting = [];
let active = 0;

export async function request(path, options) {
  const token = csrfToken;
  if (active < 2) active++;
  else await new Promise(resolve => waiting.push(resolve));
  try {
    if (token !== csrfToken) throw new ApiError(0, 'unauthenticated', null);
    return await send(path, token, options);
  } finally {
    if (waiting.length) waiting.shift()();
    else active--;
  }
}

async function send(path, token, { method = 'GET', body } = {}) {
  const headers = {};
  if (method !== 'GET' && csrfToken) headers['X-CSRF-Token'] = csrfToken;
  if (body !== undefined) headers['Content-Type'] = 'application/json';

  let response;
  try {
    response = await fetch('/api/admin/' + path, {
      method,
      headers,
      cache: 'no-store',
      body: body === undefined ? undefined : JSON.stringify(body)
    });
  } catch {
    throw new ApiError(0, 'network', null);
  }

  let data = null;
  const text = await response.text();
  if (text) {
    try {
      data = JSON.parse(text);
    } catch {
      data = null;
    }
  }

  if (token !== csrfToken) throw new ApiError(0, 'unauthenticated', null);
  if (!response.ok) {
    if (response.status === 401 && unauthorizedHandler) unauthorizedHandler();
    throw new ApiError(response.status, data?.error, data);
  }
  return data;
}

export const get = (path) => request(path);
export const post = (path, body = {}) => request(path, { method: 'POST', body });
export const put = (path, body = {}) => request(path, { method: 'PUT', body });
export const patch = (path, body = {}) => request(path, { method: 'PATCH', body });
export const del = (path) => request(path, { method: 'DELETE' });

export async function logout() {
  const result = await request('logout', { method: 'POST' });
  if (result?.status !== 'signed_out') throw new ApiError(502, 'unavailable', null);
  setCsrf('');
}

// 把 API 返回的金额（8 位小数字符串）格式化成易读形式。
export function money(value, currency = '') {
  if (value === null || value === undefined || value === '') return '—';
  const parts = /^(-?)([0-9]+)(?:[.]([0-9]{1,8}))?$/.exec(String(value));
  if (!parts) return String(value);
  const [, sign, whole, fraction = ''] = parts;
  const grouped = whole.replace(/\B(?=(?:[0-9]{3})+(?![0-9]))/g, ',');
  const text = sign + grouped + '.' + fraction.replace(/0+$/, '').padEnd(2, '0');
  return currency ? `${text} ${currency}` : text;
}

export function tokens(value) {
  if (value === null || value === undefined) return '—';
  return Number(value).toLocaleString('zh-CN');
}

export function dateTime(value) {
  if (!value) return '—';
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return String(value);
  return date.toLocaleString('zh-CN', { timeZone: 'Asia/Shanghai', hour12: false });
}

export function percent(value) {
  if (value === null || value === undefined) return '—';
  return `${Number(value).toFixed(2)}%`;
}
