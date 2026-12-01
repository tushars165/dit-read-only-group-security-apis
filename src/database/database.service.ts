import { Injectable, Logger, OnModuleDestroy } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { Pool, PoolClient, QueryResultRow, types } from 'pg';
import { AppConfig } from '../config/configuration';
import { DbActor, claimsFor } from '../common/auth-user';

// JSON output matches what PostgREST returned to the app:
// - numbers as JSON numbers (strings only when a JS number would lose precision)
// - dates/times as strings, timestamps in ISO 8601 (sessions run in UTC)
const toNumber = (v: string) => {
  const n = Number(v);
  return Number.isFinite(n) && (Number.isSafeInteger(n) || !/^-?\d+$/.test(v)) && String(n).length >= v.replace(/\.?0+$/, '').length - 1 ? n : v;
};
types.setTypeParser(20, toNumber); // int8
types.setTypeParser(1700, toNumber); // numeric
types.setTypeParser(1082, (v) => v); // date
types.setTypeParser(1114, (v) => v.replace(' ', 'T')); // timestamp
types.setTypeParser(1184, (v) => v.replace(' ', 'T').replace(/([+-]\d\d)$/, '$1:00')); // timestamptz
types.setTypeParser(1083, (v) => v); // time
types.setTypeParser(1266, (v) => v); // timetz

export type Db = PoolClient;

@Injectable()
export class DatabaseService implements OnModuleDestroy {
  private readonly logger = new Logger(DatabaseService.name);
  readonly pool: Pool;
  private readonly statementTimeoutMs: number;

  constructor(config: ConfigService<AppConfig, true>) {
    const db = config.get('database', { infer: true });
    this.statementTimeoutMs = db.statementTimeoutMs;
    this.pool = new Pool({
      connectionString: db.url,
      max: db.poolMax,
      ssl: db.ssl ? { rejectUnauthorized: false } : undefined,
      application_name: 'dits-security-api',
      options: '-c timezone=UTC',
    });
    this.pool.on('error', (err) => this.logger.error(`idle client error: ${err.message}`));
  }

  async onModuleDestroy() {
    await this.pool.end();
  }

  /** Runs a statement as the database owner. Only for trusted server-side code. */
  async query<T extends QueryResultRow = any>(sql: string, params: unknown[] = []): Promise<T[]> {
    const result = await this.pool.query<T>(sql, params as any[]);
    return result.rows;
  }

  /** Runs `fn` in a transaction as the database owner (no role switch). */
  async transaction<T>(fn: (db: Db) => Promise<T>): Promise<T> {
    const client = await this.pool.connect();
    try {
      await client.query('begin');
      const result = await fn(client);
      await client.query('commit');
      return result;
    } catch (err) {
      await client.query('rollback').catch(() => undefined);
      throw err;
    } finally {
      client.release();
    }
  }

  /**
   * Runs `fn` in a transaction as the given actor, the way PostgREST does:
   * `set local role` + `request.jwt.claims`. auth.uid(), RLS policies, grants
   * and security-definer functions then behave exactly as designed.
   */
  async as<T>(actor: DbActor, fn: (db: Db) => Promise<T>): Promise<T> {
    const client = await this.pool.connect();
    try {
      await client.query('begin');
      const role = actor.kind === 'user' ? 'authenticated' : actor.kind === 'anon' ? 'anon' : 'service_role';
      const claims =
        actor.kind === 'user' ? claimsFor(actor.user) : actor.kind === 'anon' ? { role: 'anon' } : { role: 'service_role' };
      await client.query(
        `select set_config('role', $1, true),
                set_config('request.jwt.claims', $2, true),
                set_config('request.jwt.claim.sub', $3, true),
                set_config('request.jwt.claim.role', $1, true),
                set_config('statement_timeout', $4, true)`,
        [role, JSON.stringify(claims), actor.kind === 'user' ? actor.user.id : '', String(this.statementTimeoutMs)],
      );
      const result = await fn(client);
      await client.query('commit');
      return result;
    } catch (err) {
      await client.query('rollback').catch(() => undefined);
      throw err;
    } finally {
      client.release();
    }
  }
}
