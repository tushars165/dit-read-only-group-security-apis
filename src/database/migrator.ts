import { createHash } from 'node:crypto';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { basename, join } from 'node:path';
import { Pool } from 'pg';

export interface MigrationDirs {
  bootstrapDir: string;
  appMigrationsDir: string;
  apiMigrationsDir: string;
}

export interface MigrationFile {
  source: 'app' | 'api';
  name: string;
  path: string;
  checksum: string;
}

type Log = (message: string) => void;

const LOCK_KEY = 72_917_001; // arbitrary, constant advisory-lock key for migrations

/**
 * Platform-specific statements the plain-Postgres platform layer replaces.
 * pg_cron: jobs are registered in the compatible `cron` schema instead and run
 * by the API scheduler; the extension itself isn't needed (or installed).
 */
export function adaptSql(sql: string): string {
  return sql.replace(/create\s+extension\s+if\s+not\s+exists\s+pg_cron\s*;/gi, '-- pg_cron provided by the API scheduler');
}

const sqlFiles = (dir: string) =>
  existsSync(dir)
    ? readdirSync(dir)
        .filter((f) => f.endsWith('.sql'))
        .sort()
    : [];

const checksum = (text: string) => createHash('sha256').update(text).digest('hex');

export function listMigrations(dirs: MigrationDirs): MigrationFile[] {
  const read = (source: 'app' | 'api', dir: string) =>
    sqlFiles(dir).map((name) => {
      const path = join(dir, name);
      return { source, name, path, checksum: checksum(readFileSync(path, 'utf8')) };
    });
  return [...read('app', dirs.appMigrationsDir), ...read('api', dirs.apiMigrationsDir)];
}

async function ensureLedger(pool: Pool) {
  await pool.query(`
    create schema if not exists api_meta;
    create table if not exists api_meta.schema_migrations (
      source text not null,
      name text not null,
      checksum text not null,
      applied_at timestamptz not null default now(),
      primary key (source, name)
    );
  `);
}

export async function migrationStatus(pool: Pool, dirs: MigrationDirs) {
  await ensureLedger(pool);
  const { rows } = await pool.query<{ source: string; name: string; checksum: string; applied_at: string }>(
    'select source, name, checksum, applied_at from api_meta.schema_migrations',
  );
  const applied = new Map(rows.map((r) => [`${r.source}/${r.name}`, r]));
  return listMigrations(dirs).map((m) => {
    const row = applied.get(`${m.source}/${m.name}`);
    return {
      source: m.source,
      name: m.name,
      applied: !!row,
      appliedAt: row?.applied_at ?? null,
      changedSinceApplied: !!row && row.checksum !== m.checksum,
    };
  });
}

/**
 * Applies the platform layer (idempotent, every run), then every pending
 * migration in order: the application's SQL migrations first, then the API's
 * own. Each migration runs in its own transaction; a cluster-wide advisory lock
 * keeps concurrent API instances from migrating at the same time.
 */
export async function runMigrations(pool: Pool, dirs: MigrationDirs, log: Log = () => undefined) {
  const client = await pool.connect();
  const applied: string[] = [];
  try {
    await client.query('select pg_advisory_lock($1)', [LOCK_KEY]);

    for (const file of sqlFiles(dirs.bootstrapDir)) {
      await client.query(readFileSync(join(dirs.bootstrapDir, file), 'utf8'));
    }
    await ensureLedger(pool);

    const { rows } = await client.query<{ source: string; name: string; checksum: string }>(
      'select source, name, checksum from api_meta.schema_migrations',
    );
    const done = new Map(rows.map((r) => [`${r.source}/${r.name}`, r.checksum]));

    for (const migration of listMigrations(dirs)) {
      const key = `${migration.source}/${migration.name}`;
      if (done.has(key)) {
        if (done.get(key) !== migration.checksum) {
          log(`warning: ${key} changed after it was applied; add a new migration instead of editing it`);
        }
        continue;
      }
      const sql = adaptSql(readFileSync(migration.path, 'utf8'));
      try {
        await client.query('begin');
        await client.query(sql);
        await client.query(
          'insert into api_meta.schema_migrations (source, name, checksum) values ($1, $2, $3)',
          [migration.source, migration.name, migration.checksum],
        );
        await client.query('commit');
        applied.push(key);
        log(`applied ${key}`);
      } catch (err) {
        await client.query('rollback').catch(() => undefined);
        const e = err as Error & { position?: string; where?: string };
        const where = e.position ? ` at character ${e.position} (${lineOf(sql, Number(e.position))})` : '';
        throw new Error(`migration ${basename(migration.path)} failed${where}: ${e.message}`);
      }
    }
  } finally {
    await client.query('select pg_advisory_unlock($1)', [LOCK_KEY]).catch(() => undefined);
    client.release();
  }
  return applied;
}

export async function runSeed(pool: Pool, seedFile: string) {
  if (!existsSync(seedFile)) throw new Error(`seed file not found: ${seedFile}`);
  await pool.query(readFileSync(seedFile, 'utf8'));
}

function lineOf(sql: string, position: number) {
  const line = sql.slice(0, position).split('\n').length;
  return `line ${line}`;
}
