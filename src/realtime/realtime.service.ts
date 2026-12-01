import { Injectable, Logger, OnModuleDestroy, OnModuleInit } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { Client } from 'pg';
import { Observable, Subject, interval, map, merge } from 'rxjs';
import { AppConfig } from '../config/configuration';
import { DatabaseService } from '../database/database.service';

export interface ChangeEvent {
  table: string;
  event: 'INSERT' | 'UPDATE' | 'DELETE';
  id: string | null;
  tenant_id: string | null;
  user_id: string | null;
  at: string;
}

interface Subscriber {
  userId: string;
  tenantId: string | null;
  tables: Set<string> | null;
  out: Subject<ChangeEvent>;
}

/** Tables whose rows belong to one user: only that user hears about them. */
const PER_USER_TABLES = new Set(['notifications']);

/**
 * Relays row changes (Postgres LISTEN/NOTIFY, see db/migrations/0002) to
 * Server-Sent Event streams. Events carry ids only; clients re-read through
 * the REST API, where RLS applies.
 */
@Injectable()
export class RealtimeService implements OnModuleInit, OnModuleDestroy {
  private readonly logger = new Logger(RealtimeService.name);
  private client: Client | null = null;
  private readonly subscribers = new Set<Subscriber>();
  private stopped = false;
  private readonly url: string;
  private readonly ssl: boolean;

  constructor(
    private readonly db: DatabaseService,
    config: ConfigService<AppConfig, true>,
  ) {
    const settings = config.get('database', { infer: true });
    this.url = settings.url;
    this.ssl = settings.ssl;
  }

  async onModuleInit() {
    await this.connect();
  }

  async onModuleDestroy() {
    this.stopped = true;
    for (const s of this.subscribers) s.out.complete();
    await this.client?.end().catch(() => undefined);
  }

  private async connect() {
    if (this.stopped) return;
    const client = new Client({ connectionString: this.url, ssl: this.ssl ? { rejectUnauthorized: false } : undefined });
    client.on('notification', (msg) => {
      if (msg.channel !== 'api_realtime' || !msg.payload) return;
      try {
        this.dispatch(JSON.parse(msg.payload) as ChangeEvent);
      } catch {
        /* ignore malformed payloads */
      }
    });
    client.on('error', (err) => {
      this.logger.warn(`listener connection lost: ${err.message}; reconnecting`);
      this.client = null;
      setTimeout(() => void this.connect(), 2000);
    });
    try {
      await client.connect();
      await client.query('listen api_realtime');
      this.client = client;
    } catch (err) {
      this.logger.warn(`could not start listener: ${(err as Error).message}; retrying`);
      setTimeout(() => void this.connect(), 5000);
    }
  }

  private dispatch(event: ChangeEvent) {
    for (const s of this.subscribers) {
      if (s.tables && !s.tables.has(event.table)) continue;
      if (PER_USER_TABLES.has(event.table)) {
        if (event.user_id !== s.userId) continue;
      } else if (event.tenant_id && event.tenant_id !== s.tenantId) {
        continue;
      }
      s.out.next(event);
    }
  }

  async subscribe(userId: string, tables: string[] | null): Promise<Observable<MessageEvent>> {
    const rows = await this.db.query<{ tenant_id: string | null }>('select tenant_id from public.profiles where id = $1', [userId]);
    const sub: Subscriber = {
      userId,
      tenantId: rows[0]?.tenant_id ?? null,
      tables: tables?.length ? new Set(tables) : null,
      out: new Subject<ChangeEvent>(),
    };
    this.subscribers.add(sub);
    const events = sub.out.pipe(map((e) => ({ type: 'change', data: e }) as unknown as MessageEvent));
    const heartbeat = interval(25_000).pipe(map(() => ({ type: 'ping', data: { at: new Date().toISOString() } }) as unknown as MessageEvent));
    return new Observable<MessageEvent>((observer) => {
      observer.next({ type: 'ready', data: { tables: tables ?? 'all' } } as unknown as MessageEvent);
      const subscription = merge(events, heartbeat).subscribe(observer);
      return () => {
        subscription.unsubscribe();
        this.subscribers.delete(sub);
      };
    });
  }
}
