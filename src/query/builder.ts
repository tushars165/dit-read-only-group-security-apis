/**
 * Turns a parsed query into parameterised SQL against the live schema.
 * Every identifier is checked against SchemaService metadata and quoted;
 * every value is a bind parameter. Embedded resources follow foreign keys:
 * many-to-one embeds become a JSON object, one-to-many embeds a JSON array.
 */
import { BadRequestException } from '@nestjs/common';
import { ColumnInfo, ForeignKey, RelationInfo } from '../database/schema.types';
import { Condition, Logic, OrderTerm, ParsedQuery, SelectItem } from './parser';

export const q = (ident: string) => `"${ident.replace(/"/g, '""')}"`;

export type RelationLookup = (name: string) => RelationInfo | undefined;

export class Params {
  readonly values: unknown[] = [];
  add(value: unknown): string {
    this.values.push(value);
    return `$${this.values.length}`;
  }
}

function bad(message: string): never {
  throw new BadRequestException(message);
}

function column(rel: RelationInfo, name: string): ColumnInfo {
  const col = rel.columnMap.get(name);
  if (!col) bad(`Column "${name}" does not exist on "${rel.name}"`);
  return col;
}

const isArrayType = (col: ColumnInfo) => col.castType.endsWith('[]');
const isJsonType = (col: ColumnInfo) => col.castType === 'jsonb' || col.castType === 'json';

function columnExpr(alias: string, col: ColumnInfo, jsonPath?: { op: '->' | '->>'; key: string }[], params?: Params) {
  let expr = `${alias}.${q(col.name)}`;
  if (jsonPath?.length) {
    if (!isJsonType(col)) bad(`Column "${col.name}" is not JSON`);
    for (const step of jsonPath) {
      const key = /^\d+$/.test(step.key) ? step.key : params ? params.add(step.key) : `'${step.key.replace(/'/g, "''")}'`;
      expr += ` ${step.op} ${key}`;
    }
  }
  return expr;
}

// ------------------------------------------------------------------ WHERE

export function buildCondition(rel: RelationInfo, alias: string, cond: Condition, params: Params): string {
  const col = column(rel, cond.column);
  const expr = columnExpr(alias, col, cond.jsonPath, params);
  // A ->> path yields text; a plain column compares in its own type.
  const viaText = cond.jsonPath?.length && cond.jsonPath[cond.jsonPath.length - 1].op === '->>';
  const cast = viaText ? 'text' : col.castType;
  const typed = (v: unknown) => `${params.add(v)}::${cast}`;
  let sql: string;
  switch (cond.op) {
    case 'eq':
      sql = `${expr} = ${typed(cond.value)}`;
      break;
    case 'neq':
      sql = `${expr} <> ${typed(cond.value)}`;
      break;
    case 'gt':
      sql = `${expr} > ${typed(cond.value)}`;
      break;
    case 'gte':
      sql = `${expr} >= ${typed(cond.value)}`;
      break;
    case 'lt':
      sql = `${expr} < ${typed(cond.value)}`;
      break;
    case 'lte':
      sql = `${expr} <= ${typed(cond.value)}`;
      break;
    case 'like':
    case 'ilike': {
      const pattern = String(cond.value ?? '').replace(/\*/g, '%');
      sql = `${expr}::text ${cond.op === 'like' ? 'like' : 'ilike'} ${params.add(pattern)}`;
      break;
    }
    case 'in': {
      const values = cond.value as string[];
      sql = values.length ? `${expr} = any(${params.add(values)}::${cast}[])` : 'false';
      break;
    }
    case 'is':
      sql = `${expr} is ${cond.value === 'null' ? 'null' : cond.value === 'true' ? 'true' : cond.value === 'false' ? 'false' : 'unknown'}`;
      break;
    case 'cs':
    case 'cd':
    case 'ov': {
      const opSql = cond.op === 'cs' ? '@>' : cond.op === 'cd' ? '<@' : '&&';
      if (isJsonType(col)) sql = `${expr} ${opSql} ${params.add(cond.raw ?? cond.value)}::jsonb`;
      else if (isArrayType(col)) sql = `${expr} ${opSql} ${params.add(cond.value)}::${col.castType}`;
      else bad(`Operator "${cond.op}" needs an array or JSON column ("${col.name}")`);
      break;
    }
    case 'fts':
    case 'plfts':
    case 'phfts':
    case 'wfts': {
      const fn = { fts: 'to_tsquery', plfts: 'plainto_tsquery', phfts: 'phraseto_tsquery', wfts: 'websearch_to_tsquery' }[cond.op];
      const config = cond.ftsConfig ? `${params.add(cond.ftsConfig)}::regconfig, ` : '';
      const doc = col.castType === 'tsvector' ? expr : `to_tsvector(${config ? config : ''}${expr}::text)`;
      sql = `${doc} @@ ${fn}(${config}${params.add(cond.value)})`;
      break;
    }
    default:
      bad(`Unsupported operator`);
  }
  return cond.negate ? `not (${sql})` : sql;
}

export function buildLogic(rel: RelationInfo, alias: string, logic: Logic, params: Params): string | null {
  const parts = logic.items
    .map((item) => (item.kind === 'cond' ? buildCondition(rel, alias, item, params) : buildLogic(rel, alias, item, params)))
    .filter((s): s is string => !!s);
  if (!parts.length) return null;
  const joined = parts.length === 1 ? parts[0] : `(${parts.join(logic.kind === 'and' ? ' and ' : ' or ')})`;
  return logic.negate ? `not ${joined}` : joined;
}

const TEXT_TYPES = new Set(['text', 'character varying', 'character', 'citext']);

export function buildSearch(rel: RelationInfo, alias: string, search: ParsedQuery['search'], params: Params): string | null {
  if (!search) return null;
  const cols = search.columns?.length
    ? search.columns.map((c) => column(rel, c))
    : rel.columns.filter((c) => TEXT_TYPES.has(c.castType) && !/(_path|token|hash|password)$/.test(c.name));
  if (!cols.length) return null;
  const escaped = search.term.replace(/[\\%_]/g, (m) => `\\${m}`);
  const p = params.add(`%${escaped}%`);
  return `(${cols.map((c) => `${alias}.${q(c.name)}::text ilike ${p}`).join(' or ')})`;
}

export function buildWhere(rel: RelationInfo, alias: string, parsed: Pick<ParsedQuery, 'where' | 'search' | 'includeDeleted'>, params: Params) {
  const parts: string[] = [];
  const logic = buildLogic(rel, alias, parsed.where, params);
  if (logic) parts.push(logic);
  const search = buildSearch(rel, alias, parsed.search, params);
  if (search) parts.push(search);
  if (rel.softDelete && !parsed.includeDeleted && !mentions(parsed.where, 'deleted_at')) {
    parts.push(`${alias}."deleted_at" is null`);
  }
  return parts;
}

function mentions(logic: Logic, columnName: string): boolean {
  return logic.items.some((i) => (i.kind === 'cond' ? i.column === columnName : mentions(i, columnName)));
}

export function buildOrder(rel: RelationInfo, alias: string, order: OrderTerm[]): string {
  const terms = order.map((o) => {
    column(rel, o.column);
    return `${alias}.${q(o.column)} ${o.direction}${o.nulls ? ` nulls ${o.nulls}` : ''}`;
  });
  // Stable pagination: always end with the primary key.
  for (const pk of rel.primaryKey) {
    if (!order.some((o) => o.column === pk)) terms.push(`${alias}.${q(pk)} asc`);
  }
  return terms.length ? `order by ${terms.join(', ')}` : '';
}

// ------------------------------------------------------------------ SELECT + embeds

interface EmbedJoin {
  fk: ForeignKey;
  /** true: parent holds the FK (many-to-one, object); false: child holds it (one-to-many, array) */
  toOne: boolean;
  target: RelationInfo;
}

function resolveEmbed(parent: RelationInfo, item: Extract<SelectItem, { kind: 'embed' }>, lookup: RelationLookup): EmbedJoin {
  // `client:client_id(...)` — embed through the FK on a parent column.
  const viaColumn = parent.outgoing.filter((fk) => fk.columns.length === 1 && fk.columns[0] === item.target);
  if (viaColumn.length === 1) {
    const target = lookup(viaColumn[0].refTable);
    if (target) return { fk: viaColumn[0], toOne: true, target };
  }
  const target = lookup(item.target);
  if (!target) bad(`Could not find a relationship between "${parent.name}" and "${item.target}"`);
  const matchesHint = (fk: ForeignKey) =>
    !item.hint || fk.name === item.hint || (fk.columns.length === 1 && fk.columns[0] === item.hint);
  const candidates: EmbedJoin[] = [
    ...parent.outgoing.filter((fk) => fk.refTable === target.name && matchesHint(fk)).map((fk) => ({ fk, toOne: true, target })),
    ...target.outgoing.filter((fk) => fk.refTable === parent.name && matchesHint(fk)).map((fk) => ({ fk, toOne: false, target })),
  ];
  if (!candidates.length) bad(`Could not find a relationship between "${parent.name}" and "${item.target}"`);
  if (candidates.length > 1) {
    // Composite (id, tenant_id) FKs are often declared next to single-column ones; prefer the one-column FK.
    const single = candidates.filter((c) => c.fk.columns.length === 1);
    if (single.length === 1) return single[0];
    const names = candidates.map((c) => `${item.target}!${c.fk.name}`).join(', ');
    bad(`More than one relationship between "${parent.name}" and "${item.target}"; disambiguate with one of: ${names}`);
  }
  return candidates[0];
}

export interface SelectBuild {
  list: string;
  /** extra WHERE parts for `!inner` embeds */
  innerConditions: string[];
}

let aliasCounter = 0;
const nextAlias = () => `t${++aliasCounter % 1_000_000}`;

export function buildSelectList(
  rel: RelationInfo,
  alias: string,
  items: SelectItem[],
  lookup: RelationLookup,
  params: Params,
  depth = 0,
): SelectBuild {
  if (depth > 4) bad('Embedding is limited to 4 levels');
  const out: string[] = [];
  const innerConditions: string[] = [];
  for (const item of items) {
    if (item.kind === 'column') {
      if (item.name === '*') {
        out.push(`${alias}.*`);
        continue;
      }
      const col = column(rel, item.name);
      const outName = item.alias ?? (item.jsonPath?.length ? item.jsonPath[item.jsonPath.length - 1].key : col.name);
      out.push(`${columnExpr(alias, col, item.jsonPath, params)} as ${q(outName)}`);
      continue;
    }
    const join = resolveEmbed(rel, item, lookup);
    if (!join.target.privileges.select) bad(`Resource "${join.target.name}" can't be read`);
    const child = nextAlias();
    const inner = buildSelectList(join.target, child, item.select, lookup, params, depth + 1);
    const on = join.fk.columns
      .map((c, i) =>
        join.toOne
          ? `${child}.${q(join.fk.refColumns[i])} = ${alias}.${q(c)}`
          : `${child}.${q(c)} = ${alias}.${q(join.fk.refColumns[i])}`,
      )
      .join(' and ');
    const childWhere = [on, ...inner.innerConditions];
    if (join.target.softDelete && !join.toOne) childWhere.push(`${child}."deleted_at" is null`);
    const rowSql = `select ${inner.list} from public.${q(join.target.name)} ${child} where ${childWhere.join(' and ')}`;
    const name = item.alias ?? item.target;
    const r = nextAlias();
    const expr = join.toOne
      ? `(select to_jsonb(${r}) from (${rowSql} limit 1) ${r})`
      : `coalesce((select jsonb_agg(to_jsonb(${r})) from (${rowSql}) ${r}), '[]'::jsonb)`;
    out.push(`${expr} as ${q(name)}`);
    if (item.inner) {
      innerConditions.push(join.toOne ? `${expr} is not null` : `jsonb_array_length(${expr}) > 0`);
    }
  }
  return { list: out.length ? out.join(', ') : `${alias}.*`, innerConditions };
}

// ------------------------------------------------------------------ statements

export interface Statement {
  text: string;
  values: unknown[];
}

export function buildSelect(rel: RelationInfo, parsed: ParsedQuery, lookup: RelationLookup, extraWhere: (alias: string, params: Params) => string[] = () => []) {
  const params = new Params();
  const alias = 't0';
  const select = buildSelectList(rel, alias, parsed.select, lookup, params);
  const where = [...buildWhere(rel, alias, parsed, params), ...extraWhere(alias, params), ...select.innerConditions];
  const whereSql = where.length ? `where ${where.join(' and ')}` : '';
  const order = buildOrder(rel, alias, parsed.order);
  const limit = parsed.limit !== undefined ? `limit ${parsed.limit}` : '';
  const offset = parsed.offset ? `offset ${parsed.offset}` : '';
  const rows: Statement = {
    text: `select ${select.list} from public.${q(rel.name)} ${alias} ${whereSql} ${order} ${limit} ${offset}`,
    values: params.values,
  };

  // Count uses the same filters (incl. !inner embeds) but no select list.
  const countParams = new Params();
  const countSelect = buildSelectList(rel, alias, parsed.select.filter((s) => s.kind === 'embed' && s.inner), lookup, countParams);
  const countWhere = [...buildWhere(rel, alias, parsed, countParams), ...extraWhere(alias, countParams), ...countSelect.innerConditions];
  const count: Statement = {
    text: `select count(*)::bigint as total from public.${q(rel.name)} ${alias} ${countWhere.length ? `where ${countWhere.join(' and ')}` : ''}`,
    values: countParams.values,
  };
  return { rows, count };
}

/** Wraps a data-modifying CTE so the response can use the same select/embeds as reads. */
export function wrapReturning(rel: RelationInfo, cte: string, items: SelectItem[], lookup: RelationLookup, params: Params): string {
  const select = buildSelectList(rel, 't0', items, lookup, params);
  return `with changed as (${cte} returning *) select ${select.list} from changed t0`;
}

export function writableColumn(rel: RelationInfo, name: string): ColumnInfo {
  const col = rel.columnMap.get(name);
  if (!col) bad(`Column "${name}" does not exist on "${rel.name}"`);
  if (col.generated) bad(`Column "${name}" is generated and can't be written`);
  return col;
}

/** Bind a JSON body value with an explicit cast to the column type. */
export function bindValue(col: ColumnInfo, value: unknown, params: Params): string {
  if (value === null || value === undefined) return 'null';
  if (isJsonType(col)) return `${params.add(JSON.stringify(value))}::${col.castType}`;
  if (isArrayType(col)) {
    if (!Array.isArray(value)) bad(`Column "${col.name}" expects an array`);
    const element = col.castType.slice(0, -2);
    if (element === 'jsonb' || element === 'json') return `${params.add(value.map((v) => JSON.stringify(v)))}::${col.castType}`;
    return `${params.add(value)}::${col.castType}`;
  }
  if (typeof value === 'object') return `${params.add(JSON.stringify(value))}::${col.castType}`;
  return `${params.add(value)}::${col.castType}`;
}
