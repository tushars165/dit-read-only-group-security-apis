import { INestApplication } from '@nestjs/common';
import { DocumentBuilder, OpenAPIObject, SwaggerModule } from '@nestjs/swagger';
import { SchemaService } from '../database/schema.service';
import { ColumnInfo, FunctionInfo, RelationInfo } from '../database/schema.types';
import { MODULE_DESCRIPTIONS, MODULES } from '../registry/registry';

type Schema = Record<string, unknown>;

function typeSchema(pgType: string, enumValues?: string[]): Schema {
  if (enumValues?.length) return { type: 'string', enum: enumValues };
  const t = pgType.replace(/\(.*\)/, '').trim();
  if (t.endsWith('[]')) return { type: 'array', items: typeSchema(t.slice(0, -2)) };
  if (t === 'uuid') return { type: 'string', format: 'uuid' };
  if (['integer', 'smallint'].includes(t)) return { type: 'integer' };
  if (t === 'bigint') return { type: 'string', format: 'int64', description: 'bigint (string)' };
  if (['numeric', 'real', 'double precision'].includes(t)) return { type: 'number' };
  if (t === 'boolean') return { type: 'boolean' };
  if (t === 'date') return { type: 'string', format: 'date' };
  if (t.startsWith('timestamp')) return { type: 'string', format: 'date-time' };
  if (t.startsWith('time')) return { type: 'string', example: '08:00:00' };
  if (t === 'jsonb' || t === 'json') return {};
  if (t === 'interval') return { type: 'string', example: '01:30:00' };
  return { type: 'string' };
}

const columnSchema = (c: ColumnInfo): Schema => ({
  ...typeSchema(c.type, c.enumValues),
  ...(c.nullable ? { nullable: true } : {}),
  ...(c.generated ? { readOnly: true } : {}),
});

const schemaName = (r: RelationInfo) => r.name;

function rowSchema(r: RelationInfo): Schema {
  return { type: 'object', properties: Object.fromEntries(r.columns.map((c) => [c.name, columnSchema(c)])) };
}

function writeSchema(r: RelationInfo): Schema {
  const writable = r.columns.filter((c) => !c.generated && !['created_at', 'updated_at'].includes(c.name));
  return {
    type: 'object',
    properties: Object.fromEntries(writable.map((c) => [c.name, columnSchema(c)])),
    required: writable.filter((c) => !c.nullable && !c.hasDefault).map((c) => c.name),
  };
}

const ref = (name: string) => ({ $ref: `#/components/schemas/${name}` });
const json = (schema: Schema) => ({ 'application/json': { schema } });

const LIST_PARAMS = [
  { name: 'select', in: 'query', schema: { type: 'string' }, description: 'Columns and embedded relations, e.g. `*,client:clients(id,name)`' },
  { name: 'order', in: 'query', schema: { type: 'string' }, description: 'e.g. `created_at.desc,name.asc.nullslast`' },
  { name: 'limit', in: 'query', schema: { type: 'integer', maximum: 1000 } },
  { name: 'offset', in: 'query', schema: { type: 'integer' } },
  { name: 'page', in: 'query', schema: { type: 'integer' }, description: 'Alternative to offset (with pageSize)' },
  { name: 'pageSize', in: 'query', schema: { type: 'integer' } },
  { name: 'search', in: 'query', schema: { type: 'string' }, description: 'Case-insensitive search over text columns (or searchColumns)' },
  { name: 'searchColumns', in: 'query', schema: { type: 'string' } },
  { name: 'or', in: 'query', schema: { type: 'string' }, description: 'e.g. `(status.eq.open,priority.gte.3)`' },
  { name: 'count', in: 'query', schema: { type: 'string', enum: ['exact', 'none'] } },
  { name: 'includeDeleted', in: 'query', schema: { type: 'boolean' }, description: 'Include archived rows' },
];

const FILTER_HELP =
  'Filter on any column with `column=op.value`: eq, neq, gt, gte, lt, lte, like, ilike (`*` wildcard), in.(a,b), is.null|true|false, cs/cd/ov (arrays/json), fts; prefix with `not.` to negate. `column=value` means eq.';

function resourcePaths(r: RelationInfo, paths: Record<string, Record<string, unknown>>) {
  const tag = `${r.module} · ${r.name}`;
  const base = `/${r.module}/${r.name}`;
  const name = schemaName(r);
  const label = r.name.replace(/_/g, ' ');
  const filterParams = r.columns.slice(0, 40).map((c) => ({
    name: c.name,
    in: 'query',
    required: false,
    schema: { type: 'string' },
    description: `Filter (${c.type})`,
  }));
  const listResponse = {
    200: {
      description: 'Rows and paging info',
      content: json({
        type: 'object',
        properties: {
          data: { type: 'array', items: ref(name) },
          meta: { type: 'object', properties: { total: { type: 'integer' }, limit: { type: 'integer' }, offset: { type: 'integer' }, page: { type: 'integer' }, pageSize: { type: 'integer' } } },
        },
      }),
    },
  };
  const collection: Record<string, unknown> = {};
  const item: Record<string, unknown> = {};
  const idParam = { name: 'id', in: 'path', required: true, schema: typeSchema(r.columnMap.get(r.primaryKey[0] ?? '')?.type ?? 'text') };
  const select = LIST_PARAMS[0];

  if (r.privileges.select) {
    collection.get = { tags: [tag], summary: `List ${label}`, description: FILTER_HELP, operationId: `${r.module}_${r.name}_list`, parameters: [...LIST_PARAMS, ...filterParams], responses: listResponse };
    if (r.primaryKey.length === 1) {
      item.get = { tags: [tag], summary: `Get one ${label}`, operationId: `${r.module}_${r.name}_get`, parameters: [idParam, select], responses: { 200: { description: 'The row', content: json(ref(name)) }, 404: { description: 'Not found' } } };
    }
  }
  if (r.kind === 'table') {
    if (r.privileges.insert) {
      collection.post = {
        tags: [tag],
        summary: `Create ${label}`,
        description: 'Send one object, or an array to insert many. `upsert=true` (+ `onConflict=col,...`) updates conflicting rows; `ignoreDuplicates=true` skips them.',
        operationId: `${r.module}_${r.name}_create`,
        parameters: [select, { name: 'upsert', in: 'query', schema: { type: 'boolean' } }, { name: 'onConflict', in: 'query', schema: { type: 'string' } }, { name: 'ignoreDuplicates', in: 'query', schema: { type: 'boolean' } }],
        requestBody: { required: true, content: json({ oneOf: [ref(`${name}.write`), { type: 'array', items: ref(`${name}.write`) }] }) },
        responses: { 201: { description: 'Created row(s)', content: json(ref(name)) } },
      };
    }
    if (r.privileges.update) {
      collection.patch = { tags: [tag], summary: `Update every ${label} row matching the filters`, description: FILTER_HELP, operationId: `${r.module}_${r.name}_updateMany`, parameters: [select, ...filterParams], requestBody: { required: true, content: json(ref(`${name}.write`)) }, responses: { 200: { description: 'Updated rows', content: json({ type: 'array', items: ref(name) }) } } };
      if (r.primaryKey.length === 1) {
        item.patch = { tags: [tag], summary: `Update ${label}`, operationId: `${r.module}_${r.name}_update`, parameters: [idParam, select], requestBody: { required: true, content: json(ref(`${name}.write`)) }, responses: { 200: { description: 'Updated row', content: json(ref(name)) }, 404: { description: 'Not found' } } };
      }
    }
    const canRemove = r.softDelete ? r.privileges.update : r.privileges.delete;
    if (canRemove) {
      const how = r.softDelete ? 'Archives (sets deleted_at); `hard=true` deletes permanently.' : 'Deletes permanently.';
      collection.delete = { tags: [tag], summary: `Delete every ${label} row matching the filters`, description: `${how} ${FILTER_HELP}`, operationId: `${r.module}_${r.name}_deleteMany`, parameters: [{ name: 'hard', in: 'query', schema: { type: 'boolean' } }, ...filterParams], responses: { 200: { description: 'Removed rows' } } };
      if (r.primaryKey.length === 1) {
        item.delete = { tags: [tag], summary: `Delete ${label}`, description: how, operationId: `${r.module}_${r.name}_delete`, parameters: [idParam, { name: 'hard', in: 'query', schema: { type: 'boolean' } }], responses: { 200: { description: 'Removed row', content: json(ref(name)) }, 404: { description: 'Not found' } } };
      }
    }
    if (r.softDelete && r.privileges.update && r.primaryKey.length === 1) {
      paths[`${base}/{id}/restore`] = { post: { tags: [tag], summary: `Restore archived ${label}`, operationId: `${r.module}_${r.name}_restore`, parameters: [idParam], responses: { 200: { description: 'Restored row', content: json(ref(name)) } } } };
    }
  }
  if (Object.keys(collection).length) paths[base] = collection;
  if (Object.keys(item).length) paths[`${base}/{id}`] = item;
}

function functionPaths(fns: FunctionInfo[], paths: Record<string, Record<string, unknown>>) {
  const byName = new Map<string, FunctionInfo[]>();
  for (const f of fns) byName.set(f.name, [...(byName.get(f.name) ?? []), f]);
  for (const [name, overloads] of byName) {
    const f = overloads[0];
    const args = new Map<string, FunctionInfo['args'][number]>();
    for (const o of overloads) for (const a of o.args) if (a.name) args.set(a.name, a);
    const required = overloads.length === 1 ? f.args.filter((a) => !a.hasDefault).map((a) => a.name) : [];
    const signature = overloads
      .map((o) => `${name}(${o.args.map((a) => `${a.name}${a.hasDefault ? '?' : ''} ${a.type}`).join(', ')}) → ${o.returns}`)
      .join('\n\n');
    const description = `${f.description ? `${f.description}\n\n` : ''}\`${signature}\`${f.anonCallable ? '\n\nCallable without signing in.' : ''}`;
    const op: Record<string, unknown> = {
      post: {
        tags: [`${f.module} · actions`],
        summary: name.replace(/_/g, ' '),
        description,
        operationId: `${f.module}_rpc_${name}`,
        requestBody: {
          required: required.length > 0,
          content: json({ type: 'object', properties: Object.fromEntries([...args.values()].map((a) => [a.name, typeSchema(a.type)])), required }),
        },
        responses: { 200: { description: `Result (${f.returnsSet ? 'array' : f.returnsComposite ? 'object' : f.returns})` } },
      },
    };
    if (overloads.every((o) => o.volatility !== 'volatile')) {
      op.get = {
        tags: [`${f.module} · actions`],
        summary: `${name.replace(/_/g, ' ')} (read-only)`,
        description,
        operationId: `${f.module}_rpc_${name}_get`,
        parameters: [...args.values()].map((a) => ({ name: a.name, in: 'query', required: required.includes(a.name), schema: typeSchema(a.type) })),
        responses: { 200: { description: 'Result' } },
      };
    }
    paths[`/${f.module}/rpc/${name}`] = op;
  }
}

const PUBLIC_PATHS = [
  /^\/auth\/(signup|signup-mode|login|refresh|forgot-password|reset-password|verify-email|resend-confirmation)$/,
  /^\/health$/,
  /^\/storage\/\{bucket\}\/(signed|public)\//,
  /^\/realtime\/stream$/,
  /^\/settings\/rpc\/signups_join_existing_company$/,
];

/**
 * Swagger UI helper: after a successful login/signup/refresh/reset in "Try it
 * out", the returned access token is applied automatically (Authorize), so
 * every other endpoint can be tried straight away.
 */
const AUTO_AUTHORIZE = function (res: { url: string; status: number; body?: unknown; obj?: unknown; text?: string }) {
  try {
    if (res.status >= 200 && res.status < 300 && /\/auth\/(login|signup|refresh|reset-password|verify-email|change-password)$/.test(res.url)) {
      const body = (res.obj ?? res.body ?? JSON.parse(res.text ?? '{}')) as { access_token?: string; session?: { access_token?: string } };
      const token = body.access_token ?? body.session?.access_token;
      const ui = (globalThis as unknown as { ui?: { preauthorizeApiKey: (name: string, value: string) => void } }).ui;
      if (token && ui) ui.preauthorizeApiKey('bearer', token);
    }
  } catch {
    /* ignore */
  }
  return res;
};

export const SWAGGER_UI_OPTIONS = {
  persistAuthorization: true,
  docExpansion: 'none',
  operationsSorter: 'alpha',
  filter: true,
  displayRequestDuration: true,
  tryItOutEnabled: true,
  responseInterceptor: AUTO_AUTHORIZE,
};

export function buildOpenApi(app: INestApplication, schema: SchemaService, prefix: string): OpenAPIObject {
  const builder = new DocumentBuilder()
    .setTitle('DITS Security API')
    .setDescription(
      [
        'REST API for the DITS Security platform.',
        '',
        '**Try it here**: run `POST /auth/signup` or `POST /auth/login` below — the returned token is applied automatically (no need to click Authorize). Then use any endpoint. Filter tags with the box above.',
        '',
        '**Auth**: `POST /auth/login` returns an access token; send it as `Authorization: Bearer <token>`. Refresh with `POST /auth/refresh`.',
        'Every request runs as the signed-in user inside the database, so company isolation, roles and permissions (row level security) apply to every endpoint.',
        '',
        '**Resources** (`/{module}/{resource}`): list/filter/sort/page, read, create (single or bulk, upsert), update, delete/archive, restore.',
        '**Actions** (`/{module}/rpc/{function}`): business operations such as dispatching incidents, generating invoices, publishing shifts, hiring candidates.',
        '**Files** (`/storage`), **live updates** (`/realtime/stream`, SSE), **jobs** and **schema** introspection.',
        '',
        `Modules: ${MODULES.map((m) => `\`${m}\``).join(', ')}.`,
      ].join('\n'),
    )
    .setVersion('1.0.0')
    .addBearerAuth()
    .addApiKey({ type: 'apiKey', name: 'X-Service-Key', in: 'header' }, 'service-key')
    .addServer(`/${prefix}`);
  // One tag per resource ("operations · clients") keeps sections small; type a name in the filter box to jump to it.
  for (const m of MODULES) {
    builder.addTag(`${m} · actions`, `Business operations — ${MODULE_DESCRIPTIONS[m]}`);
    for (const r of schema.listRelations().filter((x) => x.module === m)) {
      builder.addTag(`${m} · ${r.name}`, r.kind === 'view' ? 'Read-only view — list and get' : 'Table — list, get, create, update, delete');
    }
  }
  const doc = SwaggerModule.createDocument(app, builder.build(), { ignoreGlobalPrefix: true });

  doc.components ??= {};
  doc.components.schemas ??= {};
  const paths = doc.paths as unknown as Record<string, Record<string, unknown>>;
  for (const r of schema.listRelations()) {
    doc.components.schemas[schemaName(r)] = rowSchema(r) as never;
    if (r.kind === 'table') doc.components.schemas[`${schemaName(r)}.write`] = writeSchema(r) as never;
    resourcePaths(r, paths);
  }
  functionPaths(schema.listFunctions(), paths);
  doc.security = [{ bearer: [] }];
  // Endpoints that work without a token: no lock in the UI.
  for (const [path, ops] of Object.entries(paths)) {
    for (const op of Object.values(ops) as Array<Record<string, unknown>>) {
      if (PUBLIC_PATHS.some((re) => re.test(path))) op.security = [];
      else if (/^\/(jobs|schema\/reload)/.test(path)) op.security = [{ 'service-key': [] }];
    }
  }
  return doc;
}

// ------------------------------------------------------------------ module-wise documents

const PLATFORM_TAGS = ['auth', 'admin', 'storage', 'realtime', 'schema', 'jobs', 'health'];
const MODULE_TITLES: Record<string, string> = {
  platform: 'Auth & platform',
  core: 'Core (tenants, roles, permissions)',
  settings: 'Settings',
  notifications: 'Notifications',
  workforce: 'Workforce',
  operations: 'Operations',
  invoicing: 'Invoicing',
  recruitment: 'Recruitment',
  learning: 'Learning',
  assessments: 'Assessments',
};

export interface ModuleDoc {
  key: string;
  title: string;
  document: OpenAPIObject;
}

/** Collects every component schema reachable from `node` via $ref. */
function collectRefs(node: unknown, schemas: Record<string, unknown>, out: Set<string>) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) return node.forEach((n) => collectRefs(n, schemas, out));
  for (const [k, v] of Object.entries(node as Record<string, unknown>)) {
    if (k === '$ref' && typeof v === 'string' && v.startsWith('#/components/schemas/')) {
      const name = v.slice('#/components/schemas/'.length);
      if (!out.has(name)) {
        out.add(name);
        collectRefs(schemas[name], schemas, out);
      }
    } else collectRefs(v, schemas, out);
  }
}

/**
 * Splits the full document into one document per module (plus "Auth &
 * platform"), so Swagger UI can offer them in its definition dropdown. Inside
 * a module, business operations come first, then one section per resource.
 */
export function splitByModule(full: OpenAPIObject): ModuleDoc[] {
  const docs: ModuleDoc[] = [];
  const allSchemas = (full.components?.schemas ?? {}) as Record<string, unknown>;
  const tagInfo = new Map((full.tags ?? []).map((t) => [t.name, t.description]));

  const build = (key: string, pick: (tag: string) => string | null, description: string) => {
    const paths: Record<string, Record<string, unknown>> = {};
    const used = new Set<string>();
    for (const [path, ops] of Object.entries(full.paths as Record<string, Record<string, { tags?: string[] }>>)) {
      for (const [method, op] of Object.entries(ops)) {
        const tag = pick(op.tags?.[0] ?? '');
        if (!tag) continue;
        used.add(tag);
        (paths[path] ??= {})[method] = { ...op, tags: [tag] };
      }
    }
    if (!Object.keys(paths).length) return;
    const refs = new Set<string>();
    collectRefs(paths, allSchemas, refs);
    const ordered = [...used].sort((a, b) => {
      const rank = (t: string) => (t === 'actions' ? 0 : PLATFORM_TAGS.includes(t) ? 1 + PLATFORM_TAGS.indexOf(t) : 100);
      return rank(a) - rank(b) || a.localeCompare(b);
    });
    docs.push({
      key,
      title: MODULE_TITLES[key] ?? key,
      document: {
        ...full,
        info: { ...full.info, title: `DITS Security API — ${MODULE_TITLES[key] ?? key}`, description },
        tags: ordered.map((name) => ({
          name,
          description: name === 'actions' ? 'Business operations (database functions) of this module' : tagInfo.get(`${key} · ${name}`) ?? tagInfo.get(name),
        })),
        paths: paths as OpenAPIObject['paths'],
        components: {
          ...full.components,
          schemas: Object.fromEntries([...refs].map((r) => [r, allSchemas[r]])) as never,
        },
      },
    });
  };

  // Default page: every API, one section per module (platform sections first).
  const moduleOf = (tag: string) => (tag.includes(' · ') ? tag.split(' · ')[0] : tag);
  {
    const paths: Record<string, Record<string, unknown>> = {};
    for (const [path, ops] of Object.entries(full.paths as Record<string, Record<string, { tags?: string[] }>>)) {
      for (const [method, op] of Object.entries(ops)) {
        const tag = moduleOf(op.tags?.[0] ?? 'other');
        (paths[path] ??= {})[method] = { ...op, tags: [tag] };
      }
    }
    docs.push({
      key: 'all',
      title: 'All APIs — by module',
      document: {
        ...full,
        info: {
          ...full.info,
          description: [
            '**Every API, grouped by module.** Platform sections (auth, admin, storage, …) come first, then one section per module: ' +
              MODULES.map((m) => `**${m}**`).join(', ') +
              '. Inside a module, resource endpoints are `/{module}/{resource}` and business operations are `/{module}/rpc/{function}`.',
            '',
            'For a single module with one sub-section per resource, pick it in **Select a definition** (top right).',
            '',
            full.info.description ?? '',
          ].join('\n'),
        },
        tags: [
          ...PLATFORM_TAGS.map((name) => ({ name, description: tagInfo.get(name) })),
          ...MODULES.map((m) => ({ name: m, description: MODULE_DESCRIPTIONS[m] })),
        ],
        paths: paths as OpenAPIObject['paths'],
      },
    });
  }

  build(
    'platform',
    (tag) => (PLATFORM_TAGS.includes(tag) ? tag : null),
    [
      '**Start here.** Open `auth` → `POST /auth/login` (or `/auth/signup`) and click **Execute** — the token is applied automatically and stays applied when you switch definitions in the dropdown above.',
      '',
      'Then pick a module (Workforce, Operations, Invoicing, …) from **Select a definition** at the top right.',
      '',
      full.info.description ?? '',
    ].join('\n'),
  );
  for (const m of MODULES) {
    build(
      m,
      (tag) => (tag.startsWith(`${m} · `) ? tag.slice(m.length + 3) : null),
      `${MODULE_DESCRIPTIONS[m]}.\n\n**actions** = business operations (\`POST /${m}/rpc/{function}\`); every other section is one resource with list / get / create / update / delete.\n\nNot signed in yet? Switch to **Auth & platform** in the dropdown and run \`POST /auth/login\`.`,
    );
  }
  return docs;
}
