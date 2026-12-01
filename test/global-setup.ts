import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { startLocalPostgres } from '../src/cli/local-db';

/** Starts a throwaway PostgreSQL for the e2e run (outside the test sandbox). */
export default async function globalSetup() {
  const dir = mkdtempSync(join(tmpdir(), 'dits-e2e-'));
  const port = 54000 + Math.floor(Math.random() * 900);
  const pg = await startLocalPostgres({ dir: join(dir, 'pg'), port });
  process.env.E2E_DATABASE_URL = pg.url;
  process.env.E2E_DATA_DIR = dir;
  (globalThis as Record<string, unknown>).__E2E_PG__ = pg;
}
