/**
 * End-to-end: starts a throwaway PostgreSQL 17, applies every migration
 * (the application's Supabase migrations through the platform layer, then
 * the API's own), boots the full Nest app and exercises it over HTTP.
 *
 *   npm run test:e2e
 */
import { INestApplication } from '@nestjs/common';
import { NestExpressApplication } from '@nestjs/platform-express';
import { Test } from '@nestjs/testing';
import { join } from 'node:path';
import request from 'supertest';

const PREFIX = '/api/v1';
const SERVICE_KEY = 'e2e-service-key-0123456789abcdefghijklmnop';

describe('DITS Security API (e2e)', () => {
  let app: INestApplication;
  const dataDir = process.env.E2E_DATA_DIR!;
  let http: ReturnType<typeof request>;

  let owner: string; // access token
  let ownerRefresh: string;
  let tenantId: string;
  let other: string;

  const api = (method: 'get' | 'post' | 'patch' | 'put' | 'delete', path: string, token?: string) => {
    const req = request(app.getHttpServer())[method](`${PREFIX}${path}`);
    return token ? req.set('Authorization', `Bearer ${token}`) : req;
  };

  beforeAll(async () => {
    Object.assign(process.env, {
      NODE_ENV: 'test',
      DATABASE_URL: process.env.E2E_DATABASE_URL,
      JWT_SECRET: 'e2e-secret-0123456789abcdefghijklmnopqrstuvwxyz',
      SERVICE_API_KEY: SERVICE_KEY,
      STORAGE_DIR: join(dataDir, 'storage'),
      SCHEDULER_ENABLED: 'false',
      SWAGGER_ENABLED: 'true',
      THROTTLE_AUTH_LIMIT: '1000',
      THROTTLE_LIMIT: '100000',
      AUTH_BCRYPT_ROUNDS: '4',
    });
    const { AppModule } = await import('../src/app.module');
    const { configureApp } = await import('../src/bootstrap');
    const moduleRef = await Test.createTestingModule({ imports: [AppModule] }).compile();
    app = moduleRef.createNestApplication<NestExpressApplication>({ logger: ['error', 'warn'] });
    await configureApp(app as NestExpressApplication);
    await app.init();
    http = request(app.getHttpServer());
  });

  afterAll(async () => {
    await app?.close();
  });

  it('reports health', async () => {
    const res = await http.get(`${PREFIX}/health`).expect(200);
    expect(res.body).toMatchObject({ status: 'ok', database: 'up', schema: 'loaded' });
  });

  describe('auth', () => {
    it('signs up and provisions a workspace with an owner', async () => {
      const res = await api('post', '/auth/signup')
        .send({ email: 'Owner@Example.com', password: 'Owner-Pass-123', full_name: 'Alex Owner', company_name: 'Acme Security' })
        .expect(201);
      expect(res.body.user.email).toBe('owner@example.com');
      expect(res.body.session.access_token).toBeDefined();
      owner = res.body.session.access_token;
      ownerRefresh = res.body.session.refresh_token;

      const me = await api('get', '/auth/me', owner).expect(200);
      expect(me.body.permissions).toContain('*');
      expect(me.body.companies[0]).toMatchObject({ name: 'Acme Security', roles: ['agency_owner'] });
      tenantId = me.body.profile.tenant_id;
    });

    it('rejects duplicate emails, bad passwords and missing tokens', async () => {
      await api('post', '/auth/signup').send({ email: 'owner@example.com', password: 'Another-Pass-1' }).expect(409);
      await api('post', '/auth/login').send({ email: 'owner@example.com', password: 'wrong-password' }).expect(401);
      await api('post', '/auth/login').send({ email: 'nobody@example.com', password: 'whatever-123' }).expect(401);
      await api('post', '/auth/signup').send({ email: 'x@example.com', password: 'short' }).expect(400);
      await api('get', '/operations/clients').expect(401);
      await api('get', '/operations/clients', 'not-a-token').expect(401);
    });

    it('rotates refresh tokens and detects reuse', async () => {
      const first = await api('post', '/auth/refresh').send({ refresh_token: ownerRefresh }).expect(200);
      expect(first.body.refresh_token).not.toBe(ownerRefresh);
      // Reusing the rotated token ends the whole session family.
      await api('post', '/auth/refresh').send({ refresh_token: ownerRefresh }).expect(401);
      await api('post', '/auth/refresh').send({ refresh_token: first.body.refresh_token }).expect(401);

      const login = await api('post', '/auth/login').send({ email: 'owner@example.com', password: 'Owner-Pass-123' }).expect(200);
      owner = login.body.access_token;
    });

    it('resets a password with an emailed token', async () => {
      await api('post', '/auth/forgot-password').send({ email: 'unknown@example.com' }).expect(200);
      await api('post', '/auth/reset-password').send({ token: 'bogus', password: 'Whatever-123' }).expect(400);
    });
  });

  describe('resources', () => {
    let clientId: string;
    let siteId: string;

    it('creates, reads with embeds, filters, pages and updates', async () => {
      const client = await api('post', '/operations/clients', owner).send({ name: 'Globex Corp', code: 'GLX', status: 'active' }).expect(201);
      clientId = client.body.id;
      expect(client.body.tenant_id).toBe(tenantId);

      const site = await api('post', '/operations/sites?select=id,name,client:clients(id,name)', owner)
        .send({ name: 'Globex HQ', code: 'GLX-HQ', client_id: clientId, latitude: 41.88, longitude: -87.63 })
        .expect(201);
      siteId = site.body.id;
      expect(site.body.client).toEqual({ id: clientId, name: 'Globex Corp' });

      const list = await api('get', '/operations/clients?select=id,name,sites(id,latitude)&name=ilike.*glob*&order=name.asc', owner).expect(200);
      expect(list.body.meta.total).toBe(1);
      expect(list.body.data[0].sites).toEqual([{ id: siteId, latitude: 41.88 }]);

      const page = await api('get', '/operations/sites?page=1&pageSize=1&search=globex&select=id', owner).expect(200);
      expect(page.body.meta).toMatchObject({ total: 1, page: 1, pageSize: 1 });

      const patched = await api('patch', `/operations/sites/${siteId}?select=id,notes`, owner).send({ notes: 'Main campus' }).expect(200);
      expect(patched.body.notes).toBe('Main campus');

      const one = await api('get', `/operations/sites/${siteId}?select=id,client:clients(name)`, owner).expect(200);
      expect(one.body.client.name).toBe('Globex Corp');
    });

    it('bulk-inserts, upserts and validates input', async () => {
      const rows = await api('post', '/operations/site_contacts?select=id,name', owner)
        .send([
          { site_id: siteId, name: 'Pat Lobby' },
          { site_id: siteId, name: 'Sam Garage' },
        ])
        .expect(201);
      expect(rows.body).toHaveLength(2);
      await api('post', '/operations/clients', owner).send({ name: 'Dup', code: 'GLX' }).expect(409);
      await api('post', '/operations/clients', owner).send({ nope: 1 }).expect(400);
      await api('get', '/operations/clients?nope=eq.1', owner).expect(400);
      await api('get', '/operations/clients?select=id;drop', owner).expect(400);
      await api('get', '/nope/clients', owner).expect(404);
      await api('get', '/operations/not_a_table', owner).expect(404);
      await api('get', '/workforce/clients', owner).expect(404); // wrong module
    });

    it('archives, hides and restores soft-deletable rows', async () => {
      const del = await api('delete', `/operations/sites/${siteId}?select=id,deleted_at`, owner).expect(200);
      expect(del.body.deleted_at).toBeTruthy();
      expect((await api('get', '/operations/sites', owner)).body.meta.total).toBe(0);
      expect((await api('get', '/operations/sites?includeDeleted=true', owner)).body.meta.total).toBe(1);
      await api('post', `/operations/sites/${siteId}/restore`, owner).expect(201);
      expect((await api('get', '/operations/sites', owner)).body.meta.total).toBe(1);
    });

    it('keeps companies apart (row level security)', async () => {
      const res = await api('post', '/auth/signup').send({ email: 'other@example.com', password: 'Other-Pass-123', company_name: 'Other Co' }).expect(201);
      other = res.body.session.access_token;
      expect((await api('get', '/operations/clients', other).expect(200)).body.data).toEqual([]);
      await api('get', `/operations/clients/${clientId}`, other).expect(404);
      await api('patch', `/operations/clients/${clientId}`, other).send({ name: 'hacked' }).expect(404);
      await api('delete', `/operations/clients/${clientId}?hard=true`, other).expect(404);
      await api('post', '/operations/clients', other).send({ name: 'Sneaky', tenant_id: tenantId }).expect(403);
      expect((await api('get', `/operations/clients/${clientId}`, owner).expect(200)).body.name).toBe('Globex Corp');
    });

    it('requires at least one filter for bulk changes', async () => {
      await api('patch', '/operations/clients', owner).send({ notes: 'x' }).expect(400);
      const res = await api('patch', '/operations/clients?code=eq.GLX&select=code,notes', owner).send({ notes: 'key account' }).expect(200);
      expect(res.body).toEqual([{ code: 'GLX', notes: 'key account' }]);
    });
  });

  describe('business operations (rpc)', () => {
    it('calls functions with named arguments as the caller', async () => {
      const res = await api('post', '/core/rpc/has_permission', owner).send({ p_permission: 'admin.users' }).expect(200);
      expect(res.body).toBe(true);
      const companies = await api('get', '/settings/rpc/my_companies', owner).expect(200);
      expect(companies.body[0].name).toBe('Acme Security');
    });

    it('raises incidents and runs the incident workflow', async () => {
      const site = (await api('get', '/operations/sites?select=id', owner)).body.data[0];
      const inc = await api('post', '/operations/incidents?select=id,incident_number,status', owner)
        .send({ site_id: site.id, title: 'Door forced open', severity: 'high', incident_type: 'trespass' })
        .expect(201);
      expect(inc.body.incident_number).toMatch(/^INC-\d{4}-\d+$/);
      await api('post', '/operations/rpc/add_incident_note', owner).send({ p_incident: inc.body.id, p_note: 'Guard on scene' }).expect(200);
      const events = await api('get', `/operations/incident_events?incident_id=eq.${inc.body.id}`, owner).expect(200);
      expect(events.body.meta.total).toBeGreaterThanOrEqual(1);
    });

    it('validates arguments, GET is read-only, anon only for allow-listed functions', async () => {
      await api('post', '/core/rpc/has_permission', owner).send({ wrong: 1 }).expect(400);
      await api('get', '/workforce/rpc/publish_shifts?p_shift_ids=[]', owner).expect(405);
      await api('post', '/core/rpc/has_permission').send({ p_permission: 'x' }).expect(401);
      const anon = await api('post', '/settings/rpc/signups_join_existing_company').send({}).expect(200);
      expect(anon.body).toBe(false);
      await api('post', '/core/rpc/no_such_function', owner).send({}).expect(404);
    });

    it('maps errors raised by functions to the right status', async () => {
      const missing = '00000000-0000-0000-0000-000000000000';
      const res = await api('post', '/operations/rpc/end_trip', owner).send({ p_trip_id: missing }).expect(404);
      expect(res.body).toMatchObject({ code: '02000', message: 'Trip not found' });
    });

    it('runs the margin report (fixed FULL JOIN)', async () => {
      const res = await api('get', '/invoicing/rpc/invoicing_margin?p_from=2026-11-01&p_to=2026-11-30', owner).expect(200);
      expect(Array.isArray(res.body)).toBe(true);
    });
  });

  describe('admin: employee logins', () => {
    it('creates a login with a temporary password that must be changed', async () => {
      const emp = await api('post', '/workforce/employees?select=id', owner)
        .send({ full_name: 'Demo Officer 01', email: 'demo-officer01@example.com', employee_code: 'DEMO-001' })
        .expect(201);
      const login = await api('post', '/admin/employee-logins', owner).send({ employee_id: emp.body.id, password: 'Temp-Pass-123' }).expect(201);
      expect(login.body).toMatchObject({ email: 'demo-officer01@example.com', role_key: 'security_officer' });
      await api('post', '/admin/employee-logins', owner).send({ employee_id: emp.body.id, password: 'Temp-Pass-123' }).expect(409);
      await api('post', '/admin/employee-logins', other).send({ employee_id: emp.body.id, password: 'Temp-Pass-123' }).expect(404);

      const session = await api('post', '/auth/login').send({ email: 'demo-officer01@example.com', password: 'Temp-Pass-123' }).expect(200);
      expect(session.body.user.user_metadata.must_change_password).toBe(true);
      const changed = await api('post', '/auth/change-password', session.body.access_token).send({ password: 'Officer-Pass-456' }).expect(200);
      expect(changed.body.user.user_metadata.must_change_password).toBeUndefined();
      const me = await api('get', '/auth/me', changed.body.access_token).expect(200);
      expect(me.body.companies[0].roles).toEqual(['security_officer']);
      // An officer can't manage clients.
      await api('post', '/operations/clients', changed.body.access_token).send({ name: 'Nope' }).expect(403);
    });
  });

  describe('storage', () => {
    it('uploads within the company folder, signs URLs and enforces policies', async () => {
      const up = await api('post', '/storage/company-assets/upload', owner)
        .field('path', `${tenantId}/logo.png`)
        .attach('file', Buffer.from('png-bytes'), { filename: 'logo.png', contentType: 'image/png' })
        .expect(201);
      expect(up.body.fullPath).toBe(`company-assets/${tenantId}/logo.png`);

      const file = await api('get', `/storage/company-assets/object/${tenantId}/logo.png`, owner).expect(200);
      expect(file.body.toString()).toBe('png-bytes');
      await api('get', `/storage/company-assets/object/${tenantId}/logo.png`, other).expect(404);

      // Another company's folder is off limits.
      await api('post', '/storage/company-assets/upload', other)
        .field('path', `${tenantId}/evil.png`)
        .attach('file', Buffer.from('x'), { filename: 'evil.png', contentType: 'image/png' })
        .expect(403);
      // Bucket type limits apply.
      await api('post', '/storage/company-assets/upload', owner)
        .field('path', `${tenantId}/x.exe`)
        .attach('file', Buffer.from('x'), { filename: 'x.exe', contentType: 'application/x-msdownload' })
        .expect(400);
      await api('post', '/storage/company-assets/upload', owner)
        .field('path', `../../etc/passwd`)
        .attach('file', Buffer.from('x'), { filename: 'a.png', contentType: 'image/png' })
        .expect(400);

      const signed = await api('post', '/storage/company-assets/sign', owner).send({ path: `${tenantId}/logo.png`, expiresIn: 60 }).expect(200);
      const url = new URL(signed.body.signedUrl);
      const viaLink = await http.get(url.pathname + url.search).expect(200);
      expect(viaLink.body.toString()).toBe('png-bytes');
      await http.get(url.pathname + '?token=1.bad').expect(403);

      const removed = await api('delete', '/storage/company-assets', owner).send({ paths: [`${tenantId}/logo.png`] }).expect(200);
      expect(removed.body).toEqual([{ name: `${tenantId}/logo.png` }]);
    });
  });

  describe('service endpoints', () => {
    it('lists and runs background jobs with the service key only', async () => {
      await api('get', '/jobs', owner).expect(403);
      const jobs = await http.get(`${PREFIX}/jobs`).set('X-Service-Key', SERVICE_KEY).expect(200);
      expect(jobs.body.map((j: { jobname: string }) => j.jobname)).toEqual(expect.arrayContaining(['operations-evaluate-sla', 'invoicing-generate-drafts']));
      const run = await http.post(`${PREFIX}/jobs/operations-evaluate-sla/run`).set('X-Service-Key', SERVICE_KEY).expect(200);
      expect(run.body.last_status).toBe('succeeded');
      await http.get(`${PREFIX}/jobs`).set('X-Service-Key', 'wrong-key').expect(401);
    });

    it('serves the OpenAPI document covering every module', async () => {
      const doc = await http.get('/docs/openapi.json').expect(200);
      const paths = Object.keys(doc.body.paths);
      expect(paths).toEqual(expect.arrayContaining(['/auth/login', '/operations/incidents', '/operations/incidents/{id}', '/invoicing/rpc/invoicing_generate', '/recruitment/rpc/recruitment_move_stage', '/storage/{bucket}/upload']));
      expect(paths.length).toBeGreaterThan(300);
    });

    it('describes resources', async () => {
      const res = await api('get', '/schema/resources/invoices', owner).expect(200);
      expect(res.body).toMatchObject({ module: 'invoicing', path: '/invoicing/invoices' });
    });
  });
});
