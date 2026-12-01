/**
 * Database migrations from the command line.
 *
 *   npm run db:migrate          # apply pending migrations
 *   npm run db:status           # list migrations and whether they're applied
 *   npm run db:seed             # apply migrations, then load the seed file
 */
import 'dotenv/config';
import { Pool } from 'pg';
import configuration from '../config/configuration';
import { migrationStatus, runMigrations, runSeed } from '../database/migrator';

async function main() {
  const config = configuration();
  const pool = new Pool({
    connectionString: config.database.url,
    ssl: config.database.ssl ? { rejectUnauthorized: false } : undefined,
  });
  const dirs = config.database;
  try {
    if (process.argv.includes('--status')) {
      const rows = await migrationStatus(pool, dirs);
      for (const r of rows) {
        const state = r.applied ? (r.changedSinceApplied ? 'CHANGED' : 'applied') : 'PENDING';
        console.log(`${state.padEnd(8)} ${r.source}/${r.name}`);
      }
      return;
    }
    const applied = await runMigrations(pool, dirs, (m) => console.log(m));
    console.log(applied.length ? `${applied.length} migration(s) applied` : 'database is up to date');
    if (process.argv.includes('--seed')) {
      await runSeed(pool, dirs.seedFile);
      console.log(`seeded from ${dirs.seedFile}`);
    }
  } finally {
    await pool.end();
  }
}

main().catch((err) => {
  console.error(err instanceof Error ? err.message : err);
  process.exit(1);
});
