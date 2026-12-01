#!/usr/bin/env node
// Renders docs/API_CATALOG.md (every endpoint, grouped by module) from the
// API's OpenAPI document.
//   node scripts/api-catalog.mjs [http://localhost:3000/docs/openapi.json | ./openapi.json]
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const source = process.argv[2] ?? 'http://localhost:3000/docs/openapi.json';
const doc = source.startsWith('http') ? await (await fetch(source)).json() : JSON.parse(readFileSync(source, 'utf8'));
const prefix = doc.servers?.[0]?.url ?? '/api/v1';

const groups = new Map();
for (const [path, ops] of Object.entries(doc.paths)) {
  for (const [method, op] of Object.entries(ops)) {
    // per-resource tags ("operations · clients") are grouped under their module
    const raw = op.tags?.[0] ?? 'other';
    const tag = raw.endsWith(' · actions') || !raw.includes(' · ') ? raw : raw.split(' · ')[0];
    if (!groups.has(tag)) groups.set(tag, []);
    groups.get(tag).push({ method: method.toUpperCase(), path, summary: (op.summary ?? '').replace(/\|/g, '\\|') });
  }
}
const order = ['auth', 'admin', 'schema', 'storage', 'realtime', 'jobs', 'health'];
const modules = ['core', 'settings', 'notifications', 'workforce', 'operations', 'invoicing', 'recruitment', 'learning', 'assessments'];
const tagOrder = [...order, ...modules.flatMap((m) => [m, `${m} · actions`])];
const tags = [...groups.keys()].sort((a, b) => (tagOrder.indexOf(a) + 1 || 999) - (tagOrder.indexOf(b) + 1 || 999));
const describe = Object.fromEntries((doc.tags ?? []).map((t) => [t.name, t.description]));

let total = 0;
const lines = [
  '# API catalogue',
  '',
  `Generated from the OpenAPI document by \`scripts/api-catalog.mjs\`. All paths are relative to \`${prefix}\`.`,
  'Interactive docs with request/response schemas: `/docs` on a running server.',
  '',
];
const toc = [];
const body = [];
for (const tag of tags) {
  const ops = groups.get(tag).sort((a, b) => a.path.localeCompare(b.path) || a.method.localeCompare(b.method));
  total += ops.length;
  const anchor = tag.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/-+$/, '');
  toc.push(`- [${tag}](#${anchor}) — ${ops.length} endpoints`);
  body.push(`## ${tag}`, '', describe[tag] ? `${describe[tag]}\n` : '', '| Method | Path | Summary |', '| --- | --- | --- |');
  for (const op of ops) body.push(`| ${op.method} | \`${op.path}\` | ${op.summary} |`);
  body.push('');
}
lines.push(`**${total} endpoints.**`, '', ...toc, '', ...body);
const out = join(here, '../docs/API_CATALOG.md');
writeFileSync(out, lines.join('\n'));
console.log(`wrote ${out} (${total} endpoints)`);
