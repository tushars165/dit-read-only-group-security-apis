import { BadRequestException } from '@nestjs/common';
import { ColumnInfo, RelationInfo } from '../database/schema.types';
import { buildSelect, Params, bindValue } from './builder';
import { parseQuery } from './parser';

const col = (name: string, type = 'text', extra: Partial<ColumnInfo> = {}): ColumnInfo => ({
  name,
  type,
  castType: type,
  nullable: true,
  hasDefault: false,
  generated: false,
  ...extra,
});

function rel(name: string, columns: ColumnInfo[], extra: Partial<RelationInfo> = {}): RelationInfo {
  return {
    name,
    kind: 'table',
    module: 'operations',
    columns,
    columnMap: new Map(columns.map((c) => [c.name, c])),
    primaryKey: ['id'],
    outgoing: [],
    incoming: [],
    softDelete: columns.some((c) => c.name === 'deleted_at'),
    privileges: { select: true, insert: true, update: true, delete: true },
    ...extra,
  };
}

const clients = rel('clients', [col('id', 'uuid'), col('name'), col('tags', 'text[]'), col('meta', 'jsonb')]);
const sites = rel('sites', [col('id', 'uuid'), col('client_id', 'uuid'), col('name'), col('deleted_at', 'timestamp with time zone')]);
const fk = { name: 'sites_client_id_fkey', table: 'sites', columns: ['client_id'], refTable: 'clients', refColumns: ['id'] };
sites.outgoing.push(fk);
clients.incoming.push(fk);
const lookup = (n: string) => ({ clients, sites })[n as 'clients' | 'sites'];

describe('query builder', () => {
  it('binds every value as a parameter with a cast', () => {
    const { rows } = buildSelect(sites, parseQuery({ name: "eq.x'; drop table sites; --", select: 'id' }), lookup);
    expect(rows.text).toContain('t0."name" = $1::text');
    expect(rows.values).toEqual(["x'; drop table sites; --"]);
  });

  it('hides archived rows unless asked', () => {
    expect(buildSelect(sites, parseQuery({}), lookup).rows.text).toContain('t0."deleted_at" is null');
    expect(buildSelect(sites, parseQuery({ includeDeleted: 'true' }), lookup).rows.text).not.toContain('"deleted_at" is null');
    expect(buildSelect(sites, parseQuery({ deleted_at: 'not.is.null' }), lookup).rows.text).toContain('not (t0."deleted_at" is null)');
  });

  it('embeds many-to-one as an object and one-to-many as an array', () => {
    const one = buildSelect(sites, parseQuery({ select: 'id,client:clients(name)' }), lookup).rows.text;
    expect(one).toMatch(/select to_jsonb\(t\d+\) from \(select t\d+\."name" as "name" from public\."clients" t\d+ where t\d+\."id" = t0\."client_id" limit 1\)/);
    const many = buildSelect(clients, parseQuery({ select: 'id,sites(name)' }), lookup).rows.text;
    expect(many).toContain("jsonb_agg");
    expect(many).toMatch(/t\d+\."client_id" = t0\."id"/);
    expect(many).toMatch(/t\d+\."deleted_at" is null/);
  });

  it('embeds through a foreign-key column name', () => {
    const sql = buildSelect(sites, parseQuery({ select: 'owner:client_id(name)' }), lookup).rows.text;
    expect(sql).toContain('as "owner"');
  });

  it('turns !inner embeds into a filter', () => {
    const { rows, count } = buildSelect(sites, parseQuery({ select: 'id,client:clients!inner(name)' }), lookup);
    expect(rows.text).toMatch(/is not null/);
    expect(count.text).toMatch(/is not null/);
  });

  it('rejects unknown columns and relations', () => {
    expect(() => buildSelect(sites, parseQuery({ nope: 'eq.1' }), lookup)).toThrow(BadRequestException);
    expect(() => buildSelect(sites, parseQuery({ select: 'x:vendors(id)' }), lookup)).toThrow(BadRequestException);
    expect(() => buildSelect(sites, parseQuery({ order: 'secret.desc' }), lookup)).toThrow(BadRequestException);
  });

  it('supports in, array and json operators', () => {
    const { rows } = buildSelect(clients, parseQuery({ id: 'in.(a,b)', tags: 'cs.{vip}', meta: 'cs.{"tier":1}' }), lookup);
    expect(rows.text).toContain('t0."id" = any($1::uuid[])');
    expect(rows.text).toContain('t0."tags" @> $2::text[]');
    expect(rows.text).toContain('t0."meta" @> $3::jsonb');
    expect(rows.values).toEqual([['a', 'b'], ['vip'], '{"tier":1}']);
  });

  it('escapes search wildcards and always orders by the primary key', () => {
    const { rows } = buildSelect(clients, parseQuery({ search: '50%_off', order: 'name.desc' }), lookup);
    expect(rows.values).toContain('%50\\%\\_off%');
    expect(rows.text).toContain('order by t0."name" desc, t0."id" asc');
  });

  it('casts written values to the column type', () => {
    const params = new Params();
    expect(bindValue(col('meta', 'jsonb'), { a: 1 }, params)).toBe('$1::jsonb');
    expect(bindValue(col('tags', 'text[]', { castType: 'text[]' }), ['x'], params)).toBe('$2::text[]');
    expect(bindValue(col('n', 'integer'), null, params)).toBe('null');
    expect(params.values).toEqual(['{"a":1}', ['x']]);
  });
});
