/**
 * Starts a throwaway PostgreSQL 17 server for local development without Docker
 * (uses the `embedded-postgres` dev dependency). Data lives in ./.data/postgres.
 *
 *   npm run db:local            # start on port 54329 and keep running
 *   npm run db:local -- --reset # wipe the data directory first
 *
 * Then: DATABASE_URL=postgres://postgres:postgres@localhost:54329/dits
 */
import { existsSync, rmSync } from 'node:fs';
import { resolve } from 'node:path';

export async function startLocalPostgres(opts: { dir?: string; port?: number; reset?: boolean } = {}) {
  // ESM-only package: load it with a real dynamic import from CommonJS.
  const esmImport = new Function('m', 'return import(m)') as (m: string) => Promise<any>;
  const EmbeddedPostgres = (await esmImport('embedded-postgres')).default;
  const dir = opts.dir ?? resolve(__dirname, '../../.data/postgres');
  const port = opts.port ?? 54329;
  if (opts.reset && existsSync(dir)) rmSync(dir, { recursive: true, force: true });
  const fresh = !existsSync(dir);
  const pg = new EmbeddedPostgres({
    databaseDir: dir,
    user: 'postgres',
    password: 'postgres',
    port,
    persistent: true,
    onLog: () => undefined,
  });
  if (fresh) await pg.initialise();
  await pg.start();
  if (fresh) await pg.createDatabase('dits');
  return {
    url: `postgres://postgres:postgres@localhost:${port}/dits`,
    stop: () => pg.stop(),
  };
}

if (require.main === module) {
  const reset = process.argv.includes('--reset');
  startLocalPostgres({ reset })
    .then(({ url, stop }) => {
      console.log(`PostgreSQL is running: ${url}`);
      console.log('Press Ctrl+C to stop.');
      const shutdown = () => void stop().then(() => process.exit(0));
      process.on('SIGINT', shutdown);
      process.on('SIGTERM', shutdown);
    })
    .catch((err) => {
      console.error(err);
      process.exit(1);
    });
}
