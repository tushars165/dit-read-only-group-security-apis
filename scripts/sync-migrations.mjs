#!/usr/bin/env node
// Copies the application schema from the frontend (Lovable/Supabase) repo into
// db/app-migrations and refreshes the module registry.
//
//   npm run sync:migrations                       # from ../dits-read-only-security
//   npm run sync:migrations -- /path/to/frontend  # from another checkout
//
// Only new or changed files are copied; nothing is deleted. Applied migrations
// must never be edited — add a new one instead (the API warns on changes).
import { copyFileSync, existsSync, readdirSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';

const here = dirname(fileURLToPath(import.meta.url));
const root = resolve(here, '..');
const frontend = resolve(process.argv[2] ?? join(root, '../dits-read-only-security'));
const src = join(frontend, 'supabase/migrations');
const dst = join(root, 'db/app-migrations');
if (!existsSync(src)) {
  console.error(`not found: ${src}`);
  process.exit(1);
}
let added = 0;
let changed = 0;
for (const f of readdirSync(src).filter((n) => n.endsWith('.sql')).sort()) {
  const target = join(dst, f);
  const isNew = !existsSync(target);
  if (!isNew && readFileSync(target).equals(readFileSync(join(src, f)))) continue;
  if (isNew) added++;
  else changed++;
  copyFileSync(join(src, f), target);
  console.log(`${isNew ? 'added' : 'updated'} ${f}`);
}
const seed = join(frontend, 'supabase/seed.sql');
if (existsSync(seed)) copyFileSync(seed, join(root, 'db/seed.sql'));
console.log(`${added} new, ${changed} changed migration(s) from ${src}`);
if (changed) console.warn('warning: changed migrations are not re-applied to databases that already ran them');
execFileSync(process.execPath, [join(here, 'generate-registry.mjs')], { stdio: 'inherit' });
