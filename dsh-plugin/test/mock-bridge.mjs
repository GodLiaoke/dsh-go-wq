// A minimal stand-in for WQ Files' Local AI Bridge, for offline tests of the
// plugin's request/response handling. It mirrors the routes and the token
// check, not worse_query: on a device the real bridge runs inside WQ Files.

import { createServer } from 'node:http';
import { mkdtemp, readFile, writeFile, mkdir } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export async function startMockBridge(token = 'a'.repeat(64)) {
  const root = await mkdtemp(join(tmpdir(), 'wq-bridge-'));
  await mkdir(join(root, 'Library'), { recursive: true });
  await writeFile(join(root, 'Library', 'hello.txt'), 'hello from the sandbox\n');
  await writeFile(join(root, 'Library', 'Prefs.plist'), '<?xml version="1.0"?><plist/>');

  const server = createServer(async (request, response) => {
    const url = new URL(request.url, 'http://127.0.0.1');
    if (request.headers.authorization !== `Bearer ${token}`) {
      response.writeHead(401, { 'content-type': 'application/json' });
      response.end('{"ok":false,"error":"unauthorized"}');
      return;
    }
    const params = url.searchParams;
    const path = params.get('path');
    const json = (value) => {
      response.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
      response.end(JSON.stringify(value));
    };
    switch (url.pathname) {
      case '/v1/health':
        return json({ ok: true, name: 'wq-ai-bridge', port: server.address().port, writes: true });
      case '/v1/roots':
        return json({ ok: true, roots: [{ label: 'app-data', path: join(root, 'Library') }], apps: [] });
      case '/v1/list':
        return json({ ok: true, path, count: 2, total: 2, entries: [
          { name: 'hello.txt', dir: false, size: 23, mtime: 0 },
          { name: 'Prefs.plist', dir: false, size: 21, mtime: 0 },
        ] });
      case '/v1/stat':
        return json({ ok: true, path, exists: true, dir: false, size: 23 });
      case '/v1/read_text': {
        const body = await readFile(join(root, 'Library', 'hello.txt'));
        response.writeHead(200, {
          'content-type': 'text/plain; charset=utf-8',
          'x-wq-size': body.length, 'x-wq-offset': 0, 'x-wq-bytes': body.length, 'x-wq-eof': '1',
        });
        response.end(body);
        return;
      }
      case '/v1/write': {
        const chunks = [];
        for await (const chunk of request) chunks.push(chunk);
        const body = Buffer.concat(chunks);
        // Test paths are virtual ('/x/...'); keep the bytes under the fixture root.
        const name = (path ?? 'written.txt').split('/').filter(Boolean).at(-1) || 'written.txt';
        const target = join(root, 'Library', name);
        await writeFile(target, body);
        return json({ ok: true, path: path ?? target, bytes: body.length });
      }
      default:
        response.writeHead(404, { 'content-type': 'application/json' });
        response.end('{"ok":false,"error":"no_route"}');
    }
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    token,
    root,
    close: () => new Promise((resolve) => server.close(resolve)),
  };
}