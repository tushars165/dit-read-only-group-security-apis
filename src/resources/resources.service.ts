import { BadRequestException, ForbiddenException, Injectable, MethodNotAllowedException, NotFoundException } from '@nestjs/common';
import { DbActor } from '../common/auth-user';
import { DatabaseService } from '../database/database.service';
import { SchemaService } from '../database/schema.service';
import { RelationInfo } from '../database/schema.types';
import {
  bindValue,
  buildLogic,
  buildSelect,
  Params,
  q,
  RelationLookup,
  wrapReturning,
  writableColumn,
} from '../query/builder';
import { parseQuery, parseSelect, ParsedQuery } from '../query/parser';

export interface ListResult {
  data: Record<string, unknown>[];
  meta: { total: number | null; limit: number | null; offset: number; page: number | null; pageSize: number | null };
}

type Row = Record<string, unknown>;

/** Columns the API never accepts from a client body (maintained by the database). */
const PROTECTED_COLUMNS = new Set(['created_at', 'updated_at']);

@Injectable()
export class ResourcesService {
  constructor(
    private readonly db: DatabaseService,
    private readonly schema: SchemaService,
  ) {}

  private get lookup(): RelationLookup {
    return (name) => this.schema.findRelation(name);
  }

  private require(rel: RelationInfo, action: keyof RelationInfo['privileges']) {
    if (!rel.privileges[action]) {
      throw action === 'select' ? new ForbiddenException(`"${rel.name}" can't be read`) : new MethodNotAllowedException(`"${rel.name}" doesn't allow ${action}`);
    }
    if (action !== 'select' && rel.kind === 'view') {
      throw new MethodNotAllowedException(`"${rel.name}" is a read-only view`);
    }
  }

  private pkWhere(rel: RelationInfo, id: string, params: Params, alias?: string) {
    if (rel.primaryKey.length !== 1) {
      throw new BadRequestException(`"${rel.name}" has a composite key; address rows with filters instead of /:id`);
    }
    const pk = rel.columnMap.get(rel.primaryKey[0])!;
    return `${alias ? `${alias}.` : ''}${q(pk.name)} = ${params.add(id)}::${pk.castType}`;
  }

  async list(actor: DbActor, rel: RelationInfo, query: Record<string, unknown>): Promise<ListResult> {
    this.require(rel, 'select');
    const parsed = parseQuery(query);
    const { rows, count } = buildSelect(rel, parsed, this.lookup);
    return this.db.as(actor, async (db) => {
      const result = await db.query(rows.text, rows.values);
      const total = parsed.count ? Number((await db.query(count.text, count.values)).rows[0]?.total ?? 0) : null;
      const limit = parsed.limit ?? null;
      const offset = parsed.offset ?? 0;
      return {
        data: result.rows,
        meta: {
          total,
          limit,
          offset,
          page: limit ? Math.floor(offset / limit) + 1 : null,
          pageSize: limit,
        },
      };
    });
  }

  async get(actor: DbActor, rel: RelationInfo, id: string, query: Record<string, unknown>): Promise<Row> {
    this.require(rel, 'select');
    const parsed: ParsedQuery = { ...parseQuery({ select: query.select, includeDeleted: query.includeDeleted }), limit: 1, count: false };
    const { rows } = buildSelect(rel, parsed, this.lookup, (alias, params) => [this.pkWhere(rel, id, params, alias)]);
    const result = await this.db.as(actor, (db) => db.query(rows.text, rows.values));
    if (!result.rows[0]) throw new NotFoundException(`${rel.name} ${id} not found`);
    return result.rows[0];
  }

  private assertBody(body: unknown): asserts body is Row | Row[] {
    if (!body || typeof body !== 'object') throw new BadRequestException('Request body must be a JSON object or array');
  }

  private cleanRow(rel: RelationInfo, row: Row): Row {
    if (!row || typeof row !== 'object' || Array.isArray(row)) throw new BadRequestException('Each row must be a JSON object');
    const out: Row = {};
    for (const [key, value] of Object.entries(row)) {
      if (PROTECTED_COLUMNS.has(key) || value === undefined) continue;
      writableColumn(rel, key);
      out[key] = value;
    }
    return out;
  }

  /**
   * Inserts one row (object body) or many (array body). With `upsert=true`
   * conflicting rows are updated (`onConflict=col1,col2`, default: primary key);
   * with `ignoreDuplicates=true` they are skipped.
   */
  async create(actor: DbActor, rel: RelationInfo, body: unknown, query: Record<string, unknown>): Promise<Row | Row[]> {
    this.require(rel, 'insert');
    this.assertBody(body);
    const many = Array.isArray(body);
    const rows = (many ? body : [body]).map((r) => this.cleanRow(rel, r as Row));
    if (!rows.length) return [];
    if (rows.length > 1000) throw new BadRequestException('At most 1000 rows per request');

    const columns = [...new Set(rows.flatMap((r) => Object.keys(r)))];
    // Tables whose tenant_id has no column default get the caller's current
    // company filled in (RLS still checks it), so clients never need to send it.
    const fillTenant = actor.kind === 'user' && rel.columnMap.get('tenant_id')?.hasDefault === false && rows.some((r) => !('tenant_id' in r));
    if (fillTenant && !columns.includes('tenant_id')) columns.push('tenant_id');
    const params = new Params();
    let insert: string;
    if (!columns.length) {
      insert = `insert into public.${q(rel.name)} default values`;
      if (rows.length > 1) throw new BadRequestException('Rows without values can only be inserted one at a time');
    } else {
      const tuples = rows.map(
        (r) =>
          `(${columns
            .map((c) =>
              c in r ? bindValue(rel.columnMap.get(c)!, r[c], params) : c === 'tenant_id' && fillTenant ? 'public.current_tenant_id()' : 'default',
            )
            .join(', ')})`,
      );
      insert = `insert into public.${q(rel.name)} as target (${columns.map(q).join(', ')}) values ${tuples.join(', ')}`;
    }

    const upsert = /^(1|true)$/i.test(String(query.upsert ?? ''));
    const ignore = /^(1|true)$/i.test(String(query.ignoreDuplicates ?? ''));
    if (upsert || ignore) {
      const conflict = query.onConflict ? String(query.onConflict).split(',').map((c) => writableColumn(rel, c.trim()).name) : rel.primaryKey;
      if (!conflict.length) throw new BadRequestException('onConflict is required for this resource');
      const updates = columns.filter((c) => !conflict.includes(c));
      insert +=
        ignore || !updates.length
          ? ` on conflict (${conflict.map(q).join(', ')}) do nothing`
          : ` on conflict (${conflict.map(q).join(', ')}) do update set ${updates.map((c) => `${q(c)} = excluded.${q(c)}`).join(', ')}`;
    }

    const sql = wrapReturning(rel, insert, parseSelect(query.select as string | undefined), this.lookup, params);
    const result = await this.db.as(actor, (db) => db.query(sql, params.values));
    return many ? result.rows : result.rows[0] ?? null!;
  }

  async update(actor: DbActor, rel: RelationInfo, id: string, body: unknown, query: Record<string, unknown>): Promise<Row> {
    this.require(rel, 'update');
    const rows = await this.updateWhere(actor, rel, body, query, (params) => this.pkWhere(rel, id, params));
    if (!rows[0]) throw new NotFoundException(`${rel.name} ${id} not found`);
    return rows[0];
  }

  /** PATCH on the collection: updates every row matching the filters (at least one filter required). */
  async updateMany(actor: DbActor, rel: RelationInfo, body: unknown, query: Record<string, unknown>): Promise<Row[]> {
    this.require(rel, 'update');
    return this.updateWhere(actor, rel, body, query, (params) => this.filterWhere(rel, query, params));
  }

  private async updateWhere(actor: DbActor, rel: RelationInfo, body: unknown, query: Record<string, unknown>, where: (p: Params) => string) {
    this.assertBody(body);
    if (Array.isArray(body)) throw new BadRequestException('PATCH expects a JSON object');
    const values = this.cleanRow(rel, body);
    const entries = Object.entries(values);
    if (!entries.length) throw new BadRequestException('Nothing to update');
    const params = new Params();
    const set = entries.map(([c, v]) => `${q(c)} = ${bindValue(rel.columnMap.get(c)!, v, params)}`).join(', ');
    const cte = `update public.${q(rel.name)} set ${set} where ${where(params)}`;
    const sql = wrapReturning(rel, cte, parseSelect(query.select as string | undefined), this.lookup, params);
    const result = await this.db.as(actor, (db) => db.query(sql, params.values));
    return result.rows;
  }

  private filterWhere(rel: RelationInfo, query: Record<string, unknown>, params: Params): string {
    const parsed = parseQuery(query);
    const sql = buildLogic(rel, `public.${q(rel.name)}`, parsed.where, params);
    if (!sql) throw new BadRequestException('Bulk changes need at least one filter, e.g. ?status=eq.draft');
    return sql;
  }

  /**
   * Deletes a row. Resources with a `deleted_at` column are soft-deleted
   * (archived) unless `hard=true` is passed.
   */
  async remove(actor: DbActor, rel: RelationInfo, id: string, query: Record<string, unknown>): Promise<Row> {
    const rows = await this.removeWhere(actor, rel, query, (params) => this.pkWhere(rel, id, params));
    if (!rows[0]) throw new NotFoundException(`${rel.name} ${id} not found`);
    return rows[0];
  }

  async removeMany(actor: DbActor, rel: RelationInfo, query: Record<string, unknown>): Promise<Row[]> {
    return this.removeWhere(actor, rel, query, (params) => this.filterWhere(rel, query, params));
  }

  private async removeWhere(actor: DbActor, rel: RelationInfo, query: Record<string, unknown>, where: (p: Params) => string) {
    const hard = /^(1|true)$/i.test(String(query.hard ?? ''));
    const params = new Params();
    let cte: string;
    if (rel.softDelete && !hard) {
      this.require(rel, 'update');
      cte = `update public.${q(rel.name)} set "deleted_at" = now() where ${where(params)} and "deleted_at" is null`;
    } else {
      this.require(rel, 'delete');
      cte = `delete from public.${q(rel.name)} where ${where(params)}`;
    }
    const sql = wrapReturning(rel, cte, parseSelect(query.select as string | undefined), this.lookup, params);
    const result = await this.db.as(actor, (db) => db.query(sql, params.values));
    return result.rows;
  }

  /** Restores a soft-deleted row. */
  async restore(actor: DbActor, rel: RelationInfo, id: string, query: Record<string, unknown>): Promise<Row> {
    if (!rel.softDelete) throw new BadRequestException(`"${rel.name}" is not soft-deletable`);
    this.require(rel, 'update');
    const params = new Params();
    const cte = `update public.${q(rel.name)} set "deleted_at" = null where ${this.pkWhere(rel, id, params)}`;
    const sql = wrapReturning(rel, cte, parseSelect(query.select as string | undefined), this.lookup, params);
    const result = await this.db.as(actor, (db) => db.query(sql, params.values));
    if (!result.rows[0]) throw new NotFoundException(`${rel.name} ${id} not found`);
    return result.rows[0];
  }
}
