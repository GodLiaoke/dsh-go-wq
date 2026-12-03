// End-to-end check of the plugin against a bridge that speaks the same
// protocol. Run with: node --test test/bridge.test.mjs

import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { apply } from '../src/index.js';
import { startMockBridge } from './mock-bridge.mjs';

// fetch's AbortSignal.timeout keeps a 60-120 s timer alive; the assertions are
// already done, so do not make the test run wait for it.
after(() => { setImmediate(() => process.exit(0)); });

function harness() {
  const tools = new Map();
  const ctx = {
    tools: { register(tool) { tools.set(tool.name, tool); return () => tools.delete(tool.name); } },
    systemPrompt: { section() { return () => {}; } },
    effect(fn) { const dispose = fn(); return () => dispose(); },
  };
  return { ctx, tools };
}

test('registers every wq tool and one prompt section', async () => {
  const { ctx, tools } = harness();
  const result = await apply(ctx, { endpoint: 'http://127.0.0.1:9', token: 'b'.repeat(64) });
  assert.deepEqual(result.tools, ['wq_roots', 'wq_ls', 'wq_stat', 'wq_read', 'wq_find', 'wq_sqlite',
    'wq_write', 'wq_mkdir', 'wq_delete', 'wq_move']);
  assert.equal(tools.size, 10);
});

test('lists, reads and writes through the bridge', async () => {
  const bridge = await startMockBridge();
  const { ctx, tools } = harness();
  await apply(ctx, { endpoint: bridge.url, token: bridge.token, maxListing: '50' });
  try {
    const roots = await tools.get('wq_roots').execute({});
    assert.match(roots.text, /app-data/);

    const listing = await tools.get('wq_ls').execute({ path: '/var/mobile/Containers/Data/Application/x/Library' });
    assert.match(listing.text, /hello\.txt/);
    assert.match(listing.text, /Prefs\.plist/);

    const read = await tools.get('wq_read').execute({ path: '/x/Library/hello.txt' });
    assert.equal(read.text, 'hello from the sandbox\n');
    assert.equal(read.meta.eof, true);

    const write = await tools.get('wq_write').execute({ path: '/x/Library/written.txt', content: 'писали' });
    assert.equal(write.meta.bytes, Buffer.byteLength('писали'));
  } finally {
    await bridge.close();
  }
});

test('reports a wrong token instead of pretending to work', async () => {
  const bridge = await startMockBridge('c'.repeat(64));
  const { ctx, tools } = harness();
  await apply(ctx, { endpoint: bridge.url, token: 'd'.repeat(64) });
  try {
    await assert.rejects(tools.get('wq_roots').execute({}), /拒绝请求/);
  } finally {
    await bridge.close();
  }
});

test('asks for a token before calling anything', async () => {
  const { ctx, tools } = harness();
  await apply(ctx, { endpoint: 'http://127.0.0.1:9', token: '' });
  await assert.rejects(tools.get('wq_roots').execute({}), /令牌为空/);
});