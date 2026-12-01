/**
 * Parser for the PostgREST-style query language the frontend already speaks:
 *
 *   select=*,client:clients(id,name),site:sites!inner(name,zone:zones(name))
 *   status=eq.active  created_at=gte.2026-01-01  id=in.(a,b)  deleted_at=is.null
 *   name=not.ilike.*guard*   or=(name.ilike.*x*,code.eq.X,and(a.gt.1,b.lt.2))
 *   order=created_at.desc.nullslast,name
 *
 * The parser only produces a syntax tree; identifiers are validated against
 * the live schema by the builder and values are always bound as parameters.
 */
import { BadRequestException } from '@nestjs/common';

export interface SelectColumn {
  kind: 'column';
  name: string; // column name or '*'
  alias?: string;
  /** `col->a->>b` json path, kept verbatim after validation */
  jsonPath?: { op: '->' | '->>'; key: string }[];
}

export interface SelectEmbed {
  kind: 'embed';
  /** target relation (or FK column / constraint name) */
  target: string;
  alias?: string;
  hint?: string;
  inner: boolean;
  select: SelectItem[];
}

export type SelectItem = SelectColumn | SelectEmbed;

export const OPERATORS = [
  'eq',
  'neq',
  'gt',
  'gte',
  'lt',
  'lte',
  'like',
  'ilike',
  'in',
  'is',
  'cs',
  'cd',
  'ov',
  'fts',
  'plfts',
  'phfts',
  'wfts',
] as const;
export type Operator = (typeof OPERATORS)[number];

export interface Condition {
  kind: 'cond';
  column: string;
  /** json path on the column, e.g. metadata->>kind */
  jsonPath?: { op: '->' | '->>'; key: string }[];
  op: Operator;
  negate: boolean;
  value: string | string[] | null;
  /** language for full text search operators: fts(english) */
  ftsConfig?: string;
  /** the value exactly as sent (used for JSON containment) */
  raw?: string;
}

export interface Logic {
  kind: 'and' | 'or';
  negate: boolean;
  items: Array<Condition | Logic>;
}

export interface OrderTerm {
  column: string;
  direction: 'asc' | 'desc';
  nulls?: 'first' | 'last';
}

const IDENT = /^[a-zA-Z_][a-zA-Z0-9_]*$/;

function bad(message: string): never {
  throw new BadRequestException(message);
}

export function assertIdent(value: string, what = 'identifier'): string {
  if (!IDENT.test(value)) bad(`Invalid ${what} "${value}"`);
  return value;
}

/** Splits on `sep` at nesting depth 0 (parentheses and double quotes respected). */
export function splitTopLevel(input: string, sep = ','): string[] {
  const out: string[] = [];
  let depth = 0;
  let quoted = false;
  let current = '';
  for (let i = 0; i < input.length; i++) {
    const ch = input[i];
    if (ch === '"' && input[i - 1] !== '\\') quoted = !quoted;
    if (!quoted) {
      if (ch === '(') depth++;
      if (ch === ')') depth--;
      if (depth < 0) bad(`Unbalanced parentheses in "${input}"`);
      if (ch === sep && depth === 0) {
        out.push(current);
        current = '';
        continue;
      }
    }
    current += ch;
  }
  if (depth !== 0 || quoted) bad(`Unbalanced parentheses or quotes in "${input}"`);
  out.push(current);
  return out.map((s) => s.trim()).filter((s) => s.length > 0);
}

function parseJsonPath(raw: string): { name: string; jsonPath?: SelectColumn['jsonPath'] } {
  const parts = raw.split(/(->>|->)/);
  const name = parts[0].trim();
  if (parts.length === 1) return { name };
  const jsonPath: NonNullable<SelectColumn['jsonPath']> = [];
  for (let i = 1; i < parts.length; i += 2) {
    const op = parts[i] as '->' | '->>';
    const key = (parts[i + 1] ?? '').trim();
    if (!/^[a-zA-Z0-9_-]+$/.test(key)) bad(`Invalid JSON path key "${key}"`);
    jsonPath.push({ op, key });
  }
  return { name, jsonPath };
}

export function parseSelect(raw: string | undefined): SelectItem[] {
  const text = (raw ?? '*').replace(/\s+/g, '');
  if (!text) return [{ kind: 'column', name: '*' }];
  return splitTopLevel(text).map(parseSelectItem);
}

function parseSelectItem(item: string): SelectItem {
  const open = item.indexOf('(');
  // alias:rest  (but not `::` casts, which we don't support)
  let alias: string | undefined;
  let rest = item;
  const colon = item.indexOf(':');
  if (colon > 0 && (open === -1 || colon < open)) {
    alias = assertIdent(item.slice(0, colon), 'alias');
    rest = item.slice(colon + 1);
  }
  const paren = rest.indexOf('(');
  if (paren === -1) {
    if (rest === '*') return { kind: 'column', name: '*' };
    const { name, jsonPath } = parseJsonPath(rest);
    assertIdent(name, 'column');
    return { kind: 'column', name, alias, jsonPath };
  }
  if (!rest.endsWith(')')) bad(`Invalid embed "${item}"`);
  const head = rest.slice(0, paren);
  const body = rest.slice(paren + 1, -1);
  const [target, ...hints] = head.split('!');
  assertIdent(target, 'relation');
  let inner = false;
  let hint: string | undefined;
  for (const h of hints) {
    if (h === 'inner') inner = true;
    else if (h === 'left') inner = false;
    else hint = assertIdent(h, 'embed hint');
  }
  return { kind: 'embed', target, alias, hint, inner, select: body ? splitTopLevel(body).map(parseSelectItem) : [{ kind: 'column', name: '*' }] };
}

/** Parses `op.value` (optionally `not.op.value`) for column `column`. */
export function parseCondition(columnRaw: string, expr: string): Condition {
  const { name, jsonPath } = parseJsonPath(columnRaw);
  assertIdent(name, 'column');
  let negate = false;
  let rest = expr;
  if (rest.startsWith('not.')) {
    negate = true;
    rest = rest.slice(4);
  }
  const dot = rest.indexOf('.');
  let opRaw = dot === -1 ? rest : rest.slice(0, dot);
  const value = dot === -1 ? '' : rest.slice(dot + 1);
  let ftsConfig: string | undefined;
  const fts = /^(fts|plfts|phfts|wfts)\(([a-z_]+)\)$/.exec(opRaw);
  if (fts) {
    opRaw = fts[1];
    ftsConfig = fts[2];
  }
  if (!(OPERATORS as readonly string[]).includes(opRaw)) {
    // Shorthand: `status=active` means `status=eq.active`.
    if (negate) bad(`Unknown operator "${opRaw}" for "${columnRaw}"`);
    return { kind: 'cond', column: name, jsonPath, op: 'eq', negate: false, value: expr };
  }
  const op = opRaw as Operator;
  if (op === 'in') {
    if (!value.startsWith('(') || !value.endsWith(')')) bad(`"in" expects a list: ${columnRaw}=in.(a,b)`);
    return { kind: 'cond', column: name, jsonPath, op, negate, value: parseList(value.slice(1, -1)) };
  }
  if (op === 'cs' || op === 'cd' || op === 'ov') {
    const inner = value.startsWith('{') || value.startsWith('(') ? value.slice(1, -1) : value;
    return { kind: 'cond', column: name, jsonPath, op, negate, value: value.startsWith('[') ? value : parseList(inner), raw: value };
  }
  if (op === 'is') {
    const v = value.toLowerCase();
    if (!['null', 'true', 'false', 'unknown'].includes(v)) bad(`"is" accepts null, true, false or unknown`);
    return { kind: 'cond', column: name, jsonPath, op, negate, value: v };
  }
  return { kind: 'cond', column: name, jsonPath, op, negate, value, ftsConfig };
}

function parseList(body: string): string[] {
  return splitTopLevel(body).map((v) => (v.startsWith('"') && v.endsWith('"') ? v.slice(1, -1).replace(/\\"/g, '"') : v));
}

/** Parses `(a.eq.1,b.gt.2,and(c.is.null,d.lt.3))`. */
export function parseLogic(kind: 'and' | 'or', raw: string, negate = false): Logic {
  const text = raw.trim();
  if (!text.startsWith('(') || !text.endsWith(')')) bad(`${kind} expects a parenthesised list`);
  const items = splitTopLevel(text.slice(1, -1)).map((part): Condition | Logic => {
    const m = /^(not\.)?(and|or)(\(.*\))$/s.exec(part);
    if (m) return parseLogic(m[2] as 'and' | 'or', m[3], !!m[1]);
    // column.op.value — the column ends at the first dot that isn't inside a json path
    const dot = part.indexOf('.');
    if (dot === -1) bad(`Invalid condition "${part}"`);
    return parseCondition(part.slice(0, dot), part.slice(dot + 1));
  });
  return { kind, negate, items };
}

export function parseOrder(raw: string | undefined): OrderTerm[] {
  if (!raw) return [];
  return splitTopLevel(raw).map((term) => {
    const [column, ...mods] = term.split('.');
    assertIdent(column, 'order column');
    const out: OrderTerm = { column, direction: 'asc' };
    for (const m of mods) {
      if (m === 'asc' || m === 'desc') out.direction = m;
      else if (m === 'nullsfirst') out.nulls = 'first';
      else if (m === 'nullslast') out.nulls = 'last';
      else bad(`Invalid order modifier "${m}"`);
    }
    return out;
  });
}

/** Query-string keys with a special meaning (everything else is a column filter). */
export const RESERVED_PARAMS = new Set([
  'select',
  'order',
  'limit',
  'offset',
  'page',
  'pageSize',
  'count',
  'or',
  'and',
  'not.or',
  'not.and',
  'search',
  'searchColumns',
  'includeDeleted',
  'hard',
  'onConflict',
  'upsert',
  'ignoreDuplicates',
  'single',
]);

export interface ParsedQuery {
  select: SelectItem[];
  where: Logic;
  order: OrderTerm[];
  limit?: number;
  offset?: number;
  count: boolean;
  search?: { term: string; columns?: string[] };
  includeDeleted: boolean;
}

export const MAX_LIMIT = 1000;

const first = (v: unknown): string | undefined => (Array.isArray(v) ? String(v[0]) : v === undefined ? undefined : String(v));
const all = (v: unknown): string[] => (Array.isArray(v) ? v.map(String) : v === undefined ? [] : [String(v)]);

export function parseQuery(query: Record<string, unknown>, opts: { defaultLimit?: number } = {}): ParsedQuery {
  const where: Logic = { kind: 'and', negate: false, items: [] };
  for (const [key, raw] of Object.entries(query)) {
    if (RESERVED_PARAMS.has(key)) continue;
    for (const value of all(raw)) where.items.push(parseCondition(key, value));
  }
  for (const key of ['or', 'and', 'not.or', 'not.and'] as const) {
    for (const value of all(query[key])) {
      const negate = key.startsWith('not.');
      where.items.push(parseLogic(key.replace('not.', '') as 'and' | 'or', value, negate));
    }
  }

  const num = (v: string | undefined, name: string) => {
    if (v === undefined || v === '') return undefined;
    const n = Number(v);
    if (!Number.isInteger(n) || n < 0) bad(`${name} must be a non-negative integer`);
    return n;
  };
  let limit = num(first(query.limit), 'limit');
  let offset = num(first(query.offset), 'offset');
  const pageSize = num(first(query.pageSize), 'pageSize');
  const page = num(first(query.page), 'page');
  if (pageSize !== undefined || page !== undefined) {
    limit = Math.max(1, pageSize ?? opts.defaultLimit ?? 20);
    offset = (Math.max(1, page ?? 1) - 1) * limit;
  }
  limit = Math.min(limit ?? opts.defaultLimit ?? 100, MAX_LIMIT);

  const searchTerm = first(query.search)?.trim();
  const searchColumns = first(query.searchColumns)
    ?.split(',')
    .map((c) => assertIdent(c.trim(), 'search column'));

  return {
    select: parseSelect(first(query.select)),
    where,
    order: parseOrder(first(query.order)),
    limit,
    offset,
    count: first(query.count) !== 'none' && first(query.count) !== 'false',
    search: searchTerm ? { term: searchTerm.slice(0, 200), columns: searchColumns } : undefined,
    includeDeleted: /^(1|true|yes)$/i.test(first(query.includeDeleted) ?? ''),
  };
}
