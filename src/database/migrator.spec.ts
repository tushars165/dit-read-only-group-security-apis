import { adaptSql } from './migrator';

describe('adaptSql', () => {
  it('removes the pg_cron extension statement (the API provides the scheduler)', () => {
    const sql = "do $$ begin\n  create extension if not exists pg_cron;\n  perform cron.schedule('a', '* * * * *', 'select 1');\nend $$;";
    expect(adaptSql(sql)).not.toMatch(/create extension/i);
    expect(adaptSql(sql)).toContain("cron.schedule('a'");
  });
});
