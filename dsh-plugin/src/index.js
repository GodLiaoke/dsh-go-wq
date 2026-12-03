/**
 * @godliaoke/dsh-wq-bridge
 *
 * DSH Go tools for WQ Files' Local AI Bridge.
 *
 * WQ Files holds worse_query sandbox extensions for other apps' containers.
 * Those extensions are process-local, so the agent can not use them directly;
 * WQ Files exposes them on 127.0.0.1 behind a token and these tools speak to
 * that endpoint. Nothing is stored or cached here: every call is one request.
 */

import { defineTool } from '@deepseek-ai/dsh-tools';
import z from '@deepseek-ai/schemastery';

export const name = 'dsh-wq-bridge';

export const inject = ['tools', 'systemPrompt', 'sandboxPolicy'];

export const Config = z.object({
  endpoint: z.string().default('http://127.0.0.1:8787')
    .description('WQ Files → Settings → AI Bridge 显示的地址（含端口）。'),
  token: z.string().default('')
    .description('WQ Files → Settings → AI Bridge 的令牌；复制后不会显示第二次。'),
  maxListing: z.string().default('500')
    .description('一次目录列表最多显示的条目数（10-5000）。'),
});

const SYSTEM_PROMPT = [
  'wq_* 工具通过 WQ Files 的本地 AI 桥访问 iOS 上其他应用的数据容器（App Data、App Groups、扩展、守护进程、系统数据）。',
  '这些路径沙箱通常不可见：普通 ls/cat 会失败，改用 wq_ls、wq_read、wq_find。',
  'wq_read 的分片用 offset/length，大文件不要一次读完。',
  'wq_write、wq_mkdir、wq_delete、wq_move 会改动其他应用的数据：先确认绝对路径和用户意图，再执行。',
  '桥接未开启或令牌错误时，工具会返回具体原因；不要伪造文件内容或声称已写入。',
  '读取前先用 wq_roots 找到目标应用容器（bundle id → 路径映射）。',
].join('\n');

const TEXT_OUTPUT = {
  schema: {
    type: 'object',
    additionalProperties: false,
    properties: {
      text: { type: 'string', required: true },
      meta: { type: 'json', required: true },
    },
  },
  render: (_args, value) => [{ type: 'text', text: value.text }],
};

function createClient(config) {
  const base = String(config.endpoint || '').trim().replace(/\/+$/, '');
  const token = String(config.token || '').trim();

  function ensure() {
    if (!base) throw new Error('WQ AI Bridge 地址为空：在插件设置里填 WQ Files 显示的 http://127.0.0.1:<端口>。');
    if (!token) throw new Error('WQ AI Bridge 令牌为空：在插件设置里粘贴 WQ Files → Settings → AI Bridge 的令牌。');
  }

  async function call(method, route, { params, body, timeoutMs = 60000 } = {}) {
    ensure();
    let url;
    try {
      url = new URL(base + route);
    } catch {
      throw new Error(`WQ AI Bridge 地址无效：${base}`);
    }
    for (const [key, value] of Object.entries(params || {})) {
      if (value === undefined || value === null || value === '') continue;
      url.searchParams.set(key, String(value));
    }
    let response;
    try {
      response = await fetch(url, {
        method,
        headers: {
          authorization: `Bearer ${token}`,
          ...(body ? { 'content-type': 'application/octet-stream' } : {}),
        },
        body,
        signal: AbortSignal.timeout(timeoutMs),
      });
    } catch (error) {
      if (error?.name === 'TimeoutError') throw new Error(`WQ AI Bridge 超时（${timeoutMs}ms）：${route}`);
      throw new Error(`连不上 WQ AI Bridge（${base}）：确认 WQ Files 正在前台运行、开关已打开。原始错误：${error?.message || error}`);
    }
    const type = response.headers.get('content-type') || '';
    if (type.includes('application/json')) {
      const data = await response.json().catch(() => ({}));
      if (!response.ok || data.ok === false) {
        const reason = data.message || data.error || `HTTP ${response.status}`;
        throw new Error(`WQ AI Bridge 拒绝请求：${reason}`);
      }
      return data;
    }
    const buffer = Buffer.from(await response.arrayBuffer());
    return { buffer, headers: Object.fromEntries(response.headers.entries()) };
  }

  return { call, base };
}

function formatEntry(entry) {
  const kind = entry.dir ? 'd' : entry.link ? 'l' : '-';
  const size = entry.dir ? '-' : String(entry.size ?? 0);
  return `${kind} ${size.padStart(9)} ${entry.name}`;
}

function makeTool(name, description, parameters, run, timeoutMs = 60000) {
  const tool = defineTool({
    name,
    description,
    parameters,
    timeoutMs,
    isConcurrencySafe: () => true,
    output: TEXT_OUTPUT,
    async execute(args) {
      const { text, meta } = await run(args || {});
      return { text, meta: meta || {} };
    },
  });
  tool.parameters.additionalProperties = false;
  return tool;
}

export function createTools(client, config) {
  const listing = Math.max(10, Math.min(5000, Number(config.maxListing) || 500));
  const tools = [];

  tools.push(makeTool('wq_roots',
    '列出 WQ AI Bridge 能到达的容器根目录，以及每个已安装应用/扩展的容器路径（bundle id、显示名）。用它定位目标应用的数据目录。',
    {},
    async () => {
      const data = await client.call('GET', '/v1/roots');
      const lines = ['roots:'];
      for (const root of data.roots || []) lines.push(`  ${root.label}\t${root.path}`);
      lines.push(`apps (${(data.apps || []).length}):`);
      for (const app of (data.apps || []).slice(0, listing)) {
        lines.push(`  ${app.bundle || '?'}\t${app.name || ''}\t${app.path}`);
      }
      return { text: lines.join('\n'), meta: { apps: (data.apps || []).length } };
    }));

  tools.push(makeTool('wq_ls',
    '列出其他应用容器里的一个绝对路径（worse_query）。返回类型、大小、mtime、权限。',
    {
      path: { type: 'string', required: true, description: '绝对路径，例如 /var/mobile/Containers/Data/Application/<UUID>/Library。' },
      max: { type: 'integer', description: `最多条目数（默认 ${listing}）。` },
    },
    async (args) => {
      const data = await client.call('GET', '/v1/list', { params: { path: args.path, max: args.max ?? listing } });
      const lines = [`${data.path}  (${data.count}/${data.total})`];
      for (const entry of (data.entries || []).slice(0, listing)) lines.push(formatEntry(entry));
      return { text: lines.join('\n'), meta: { path: data.path, count: data.count, total: data.total } };
    }));

  tools.push(makeTool('wq_stat',
    '查看一个路径（目录或文件）的详情：是否存在、大小、mtime、uid/gid、权限、是否可读。',
    { path: { type: 'string', required: true, description: '绝对路径。' } },
    async (args) => {
      const data = await client.call('GET', '/v1/stat', { params: { path: args.path } });
      return {
        text: JSON.stringify({
          path: data.path, exists: data.exists, dir: data.dir, link: data.link, size: data.size,
          mtime: data.mtime, mode: data.mode === undefined ? undefined : Number(data.mode).toString(8),
          uid: data.uid, gid: data.gid, readable: data.readable, error: data.error,
        }, null, 2),
        meta: { path: data.path, exists: data.exists },
      };
    }));

  tools.push(makeTool('wq_read',
    '读取其他应用容器里的文件片段（worse_query）。默认最多 256 KiB；大文件用 offset/length 分片。二进制文件返回十六进制摘要。',
    {
      path: { type: 'string', required: true, description: '绝对路径。' },
      offset: { type: 'integer', description: '起始字节，默认 0。' },
      length: { type: 'integer', description: '读取字节数，默认 262144，最大 8388608。' },
      text: { type: 'boolean', description: '按 UTF-8 文本返回（默认 true）；false 返回十六进制预览。' },
    },
    async (args) => {
      const asText = args.text !== false;
      const route = asText ? '/v1/read_text' : '/v1/read';
      const data = await client.call('GET', route, {
        params: { path: args.path, offset: args.offset ?? 0, length: args.length ?? 262144 },
        timeoutMs: 120000,
      });
      if (asText) {
        return {
          text: data.buffer.toString('utf8'),
          meta: {
            path: args.path, bytes: Number(data.headers['x-wq-bytes']), size: Number(data.headers['x-wq-size']),
            offset: Number(data.headers['x-wq-offset']), eof: data.headers['x-wq-eof'] === '1',
          },
        };
      }
      const preview = data.buffer.subarray(0, 4096).toString('hex').replace(/(.{64})/g, '$1\n');
      return {
        text: `hex preview (${data.buffer.length} bytes):\n${preview}`,
        meta: { path: args.path, bytes: data.buffer.length, hex: true },
      };
    }));

  tools.push(makeTool('wq_find',
    '在其他应用容器里按文件名（默认）或文件内容搜索。有遍历与深度上限；结果带 match 字段。',
    {
      path: { type: 'string', required: true, description: '搜索根目录的绝对路径。' },
      q: { type: 'string', required: true, description: '要查找的文本（不区分大小写）。' },
      content: { type: 'boolean', description: '同时搜索文件内容（默认 false，只搜名字）。' },
      max: { type: 'integer', description: '最多结果数，默认 50。' },
      depth: { type: 'integer', description: '递归深度，默认 6。' },
    },
    async (args) => {
      const data = await client.call('GET', '/v1/search', {
        params: { path: args.path, q: args.q, content: args.content ? 1 : 0, max: args.max ?? 50, depth: args.depth ?? 6 },
        timeoutMs: 120000,
      });
      const lines = [`${data.results?.length || 0} hit(s) under ${data.root}, visited ${data.visited}${data.truncated ? ' (truncated)' : ''}`];
      for (const hit of data.results || []) {
        lines.push(`${hit.dir ? 'd' : '-'} ${hit.path}${hit.match === 'content' ? '  [content]' : ''}`);
      }
      return { text: lines.join('\n'), meta: { hits: data.results?.length || 0, visited: data.visited } };
    }));

  tools.push(makeTool('wq_sqlite',
    '只读查询其他应用的 SQLite 数据库（worse_query）：默认列出表结构。单次最多 200 行。',
    {
      path: { type: 'string', required: true, description: '数据库文件绝对路径。' },
      sql: { type: 'string', description: 'SELECT 语句；默认 SELECT name, type, sql FROM sqlite_master LIMIT 50。' },
      max: { type: 'integer', description: '最多行数，默认 200。' },
    },
    async (args) => {
      const data = await client.call('GET', '/v1/sqlite', {
        params: { path: args.path, sql: args.sql, max: args.max ?? 200 },
        timeoutMs: 120000,
      });
      const columns = data.columns || [];
      const lines = [columns.join('\t')];
      for (const row of data.rows || []) lines.push(row.map(value => value === null ? 'NULL' : String(value)).join('\t'));
      if (data.truncated) lines.push('… (truncated)');
      return { text: lines.join('\n'), meta: { path: data.path, rows: data.rows?.length || 0 } };
    }));

  tools.push(makeTool('wq_write',
    '覆盖写入其他应用容器里的一个文件（worse_query；需要 WQ Files 里打开 Allow Writes）。先备份行为由 WQ 负责。',
    {
      path: { type: 'string', required: true, description: '目标文件绝对路径。' },
      content: { type: 'string', required: true, description: '完整的 UTF-8 文本内容。' },
    },
    async (args) => {
      const body = Buffer.from(String(args.content ?? ''), 'utf8');
      const data = await client.call('POST', '/v1/write', { params: { path: args.path }, body, timeoutMs: 120000 });
      return { text: `wrote ${data.bytes} bytes to ${data.path}`, meta: { path: data.path, bytes: data.bytes } };
    }));

  tools.push(makeTool('wq_mkdir',
    '在其他应用容器里创建一个目录（需要 Allow Writes）。',
    { path: { type: 'string', required: true, description: '新目录的绝对路径。' } },
    async (args) => {
      const data = await client.call('POST', '/v1/create', { params: { path: args.path, dir: 1 } });
      return { text: `created directory ${data.path}`, meta: { path: data.path } };
    }));

  tools.push(makeTool('wq_delete',
    '删除其他应用容器里的一个文件或空目录（需要 Allow Writes）；recursive 必须同时给 confirm。',
    {
      path: { type: 'string', required: true, description: '要删除的绝对路径。' },
      recursive: { type: 'boolean', description: '删除整棵子树（默认 false）。' },
      confirm: { type: 'boolean', description: '递归删除时必须是 true。' },
    },
    async (args) => {
      const data = await client.call('POST', '/v1/delete', {
        params: { path: args.path, recursive: args.recursive ? 1 : 0, confirm: args.confirm ? 1 : 0 },
        timeoutMs: 120000,
      });
      return { text: `deleted ${data.path}${data.deleted ? ` (${data.deleted} items)` : ''}`, meta: { path: data.path } };
    }));

  tools.push(makeTool('wq_move',
    '把其他应用容器里的一个文件/目录移动到同卷的另一个目录（需要 Allow Writes）。',
    {
      path: { type: 'string', required: true, description: '源绝对路径。' },
      dest: { type: 'string', required: true, description: '目标目录绝对路径。' },
    },
    async (args) => {
      const data = await client.call('POST', '/v1/move', { params: { path: args.path, dest: args.dest } });
      return { text: `moved ${data.path} → ${data.dest}`, meta: { path: data.path, dest: data.dest } };
    }));

  return tools;
}

export async function apply(ctx, config) {
  const client = createClient(config);
  const tools = createTools(client, config);
  const disposers = [];
  for (const tool of tools) disposers.push(ctx.tools.register(tool));
  disposers.push(ctx.systemPrompt.section({
    name: 'dsh-wq-bridge',
    order: 520,
    text: SYSTEM_PROMPT,
    interpolate: false,
  }));
  ctx.effect(() => () => {
    for (const dispose of disposers) {
      try {
        dispose();
      } catch {
        // A tool that was already retired needs no second cleanup.
      }
    }
  });
  return { tools: tools.map(tool => tool.name) };
}