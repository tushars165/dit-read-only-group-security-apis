import { SchedulerService } from './scheduler.service';

describe('SchedulerService.isDue', () => {
  const at = (iso: string) => new Date(iso);
  it('matches cron expressions in UTC at minute resolution', () => {
    expect(SchedulerService.isDue('*/5 * * * *', at('2026-12-01T10:15:00Z'))).toBe(true);
    expect(SchedulerService.isDue('*/5 * * * *', at('2026-12-01T10:16:00Z'))).toBe(false);
    expect(SchedulerService.isDue('0 2 * * *', at('2026-12-01T02:00:00Z'))).toBe(true);
    expect(SchedulerService.isDue('0 2 * * *', at('2026-12-01T03:00:00Z'))).toBe(false);
    expect(SchedulerService.isDue('15 * * * *', at('2026-12-01T07:15:00Z'))).toBe(true);
  });
  it('ignores invalid expressions', () => {
    expect(SchedulerService.isDue('not cron', at('2026-12-01T10:15:00Z'))).toBe(false);
  });
});
