import { Injectable, Logger } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { Cron } from '@nestjs/schedule';
import { parseExpression } from 'cron-parser';
import { AppConfig } from '../config/configuration';
import { DatabaseService } from '../database/database.service';

interface Job {
  jobid: string;
  jobname: string | null;
  schedule: string;
  command: string;
}

/** Commands the scheduler will run: calls of public.* functions only. */
const SAFE_COMMAND = /^\s*select\s+public\.[a-z0-9_]+\s*\([^;]*\)\s*;?\s*$/i;

/**
 * Runs the background jobs the migrations register with cron.schedule()
 * (invoice generation & reminders, SLA/patrol/fleet/facility evaluation,
 * learning rules, recruitment housekeeping, data retention purges).
 *
 * Checks every minute (UTC, like pg_cron). Each due job runs under a
 * Postgres advisory lock, so with several API instances it still runs once.
 */
@Injectable()
export class SchedulerService {
  private readonly logger = new Logger(SchedulerService.name);
  private readonly enabled: boolean;
  private running = false;

  constructor(
    private readonly db: DatabaseService,
    config: ConfigService<AppConfig, true>,
  ) {
    this.enabled = config.get('scheduler', { infer: true }).enabled;
  }

  static isDue(schedule: string, minute: Date): boolean {
    try {
      const it = parseExpression(schedule, { currentDate: new Date(minute.getTime() - 1000), tz: 'UTC' });
      return it.next().getTime() === minute.getTime();
    } catch {
      return false;
    }
  }

  @Cron('0 * * * * *', { name: 'cron-jobs' })
  async tick() {
    if (!this.enabled || this.running) return;
    this.running = true;
    try {
      const minute = new Date();
      minute.setUTCSeconds(0, 0);
      const jobs = await this.db.query<Job>('select jobid::text, jobname, schedule, command from cron.job where active');
      for (const job of jobs.filter((j) => SchedulerService.isDue(j.schedule, minute))) {
        await this.run(job, minute);
      }
    } catch (err) {
      this.logger.error(`scheduler tick failed: ${(err as Error).message}`);
    } finally {
      this.running = false;
    }
  }

  async run(job: Job, minute = new Date()) {
    if (!SAFE_COMMAND.test(job.command)) {
      this.logger.warn(`skipping job ${job.jobname ?? job.jobid}: unsupported command`);
      return;
    }
    const client = await this.db.pool.connect();
    const started = new Date();
    try {
      // Lock per job+minute so only one instance runs it.
      const lock = await client.query<{ ok: boolean }>('select pg_try_advisory_lock(hashtext($1)) as ok', [`cron:${job.jobid}`]);
      if (!lock.rows[0]?.ok) return;
      try {
        const done = await client.query(
          `select 1 from cron.job_run_details where jobid = $1 and start_time >= $2 and status = 'succeeded' limit 1`,
          [job.jobid, minute.toISOString()],
        );
        if (done.rowCount) return;
        let status = 'succeeded';
        let message = 'ok';
        try {
          await client.query(job.command);
        } catch (err) {
          status = 'failed';
          message = (err as Error).message;
          this.logger.error(`job ${job.jobname ?? job.jobid} failed: ${message}`);
        }
        await client.query(
          `insert into cron.job_run_details (jobid, command, status, return_message, start_time, end_time) values ($1, $2, $3, $4, $5, now())`,
          [job.jobid, job.command, status, message.slice(0, 2000), started.toISOString()],
        );
      } finally {
        await client.query('select pg_advisory_unlock(hashtext($1))', [`cron:${job.jobid}`]);
      }
    } finally {
      client.release();
    }
  }

  async jobs() {
    return this.db.query(`
      select j.jobid, j.jobname, j.schedule, j.command, j.active,
             d.status as last_status, d.start_time as last_run_at, d.return_message as last_message
        from cron.job j
        left join lateral (
          select status, start_time, return_message from cron.job_run_details r
           where r.jobid = j.jobid order by start_time desc limit 1
        ) d on true
       order by j.jobname`);
  }

  /** Keeps the run log short. */
  @Cron('0 15 4 * * *', { name: 'cron-log-retention' })
  async purgeRunLog() {
    if (!this.enabled) return;
    await this.db.query(`delete from cron.job_run_details where start_time < now() - interval '14 days'`).catch(() => undefined);
  }
}
