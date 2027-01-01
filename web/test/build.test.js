import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { build } from 'vite';

const root = fileURLToPath(new URL('../', import.meta.url));

test('生产构建遇到 Svelte 编译警告时失败', async (t) => {
  const dir = await mkdtemp(join(root, 'test/warning-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const entry = join(dir, 'Probe.svelte');
  await writeFile(entry, '<p>probe</p><style>.unused { color: red }</style>');
  await assert.rejects(build({
    root,
    logLevel: 'silent',
    build: { write: false, lib: { entry, formats: ['es'] } }
  }), /css_unused_selector/);
});
