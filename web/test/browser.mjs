import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { createServer } from 'node:http';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, extname } from 'node:path';

const chrome = process.env.CHROME_BIN || (process.platform === 'darwin'
  ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
  : 'google-chrome');

// 只提供构建产物和测试脚本，管理接口由页面内的 fetch 替身接管。
test('管理台生产包：会话、账单分页、金额与渠道批量加载', async (t) => {
  const profile = await mkdtemp(join(tmpdir(), 'gw-browser-'));
  t.after(() => rm(profile, { recursive: true, force: true, maxRetries: 3 }));
  const fixture = await readFile(new URL('flows.js', import.meta.url), 'utf8');
  const server = createServer(async (req, res) => {
    try {
      const path = req.url === '/admin/' ? 'index.html' : req.url.slice('/admin/'.length);
      if (!req.url.startsWith('/admin/') || !/^(assets\/)?[\w-]+\.[\w]+$/.test(path)) {
        res.writeHead(404).end();
        return;
      }
      const type = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css' };
      const data = await readFile(new URL('../dist/' + path, import.meta.url));
      res.setHeader('Content-Type', type[extname(path)] || 'application/octet-stream');
      res.setHeader('Content-Security-Policy', "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'none'");
      res.end(path === 'index.html' ? data.toString().replace('<head>', () => '<head><script>' + fixture + '</script>') : data);
    } catch {
      res.writeHead(404).end();
    }
  });
  await promisify(server.listen.bind(server))(0, '127.0.0.1');
  t.after(() => server.close());
  const url = 'http://127.0.0.1:' + server.address().port + '/admin/#/reconcile';
  const { stdout } = await promisify(execFile)(chrome, [
    '--headless', '--disable-background-networking', '--disable-sync', '--no-first-run',
    '--user-data-dir=' + profile, '--virtual-time-budget=10000', '--dump-dom', url
  ], { timeout: 30000 });
  const result = stdout.match(/<output id="test-result">([^<]*)<\/output>/)?.[1];
  assert.equal(result, 'passed', result || '未收到测试结果，请检查管理台入口和脚本加载');
});
