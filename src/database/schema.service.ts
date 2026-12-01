import { Injectable, Logger, NotFoundException } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { AppConfig } from '../config/configuration';
import { DatabaseService } from './database.service';
import { ColumnInfo, ForeignKey, FunctionInfo, RelationInfo } from './schema.types';
import { MODULES, moduleOfFunction, moduleOfResource } from '../registry/registry';

/**
 * Live description of the API surface, read from the database catalogue:
 * every table/view and function in `public` that role `authenticated` has a
 * grant on. Endpoints are validated against this, so an identifier that isn't
 * here can never reach SQL.
 */
@Injectable()
export class SchemaService {
  private readonly logger = new Logger(SchemaService.name);
  private relations = new Map<string, RelationInfo>();
  private functions = new Map<string, FunctionInfo[]>();
  private loadedAt: Date | null = null;
  private readonly anonAllow: Set<string>;

  constructor(
    private readonly db: DatabaseService,
    config: ConfigService<AppConfig, true>,
  ) {
    this.anonAllow = new Set(config.get('anonRpcAllowlist', { infer: true }));
  }

  get ready() {
    return this.loadedAt !== null;
  }

  listRelations(): RelationInfo[] {
    return [...this.relations.values()].sort((a, b) => a.name.localeCompare(b.name));
  }

  listFunctions(): FunctionInfo[] {
    return [...this.functions.values()].flat().sort((a, b) => a.name.localeCompare(b.name));
  }

  findRelation(name: string): RelationInfo | undefined {
    return this.relations.get(name);
  }

  relation(name: string, module?: string): RelationInfo {
    const rel = this.relations.get(name);
    if (!rel || (module && rel.module !== module)) {
      throw new NotFoundException(
        module ? `Unknown resource "${module}/${name}"` : `Unknown resource "${name}"`,
      );
    }
    return rel;
  }

  functionOverloads(name: string, module?: string): FunctionInfo[] {
    const list = this.functions.get(name) ?? [];
    const filtered = module ? list.filter((f) => f.module === module) : list;
    if (!filtered.length) {
      throw new NotFoundException(module ? `Unknown function "${module}/${name}"` : `Unknown function "${name}"`);
    }
    return filtered;
  }

  async load() {
    const [relRows, colRows, pkRows, fkRows, fnRows] = await Promise.all([
      this.db.query<{
        name: string;
        relkind: string;
        sel: boolean;
        ins: boolean;
        upd: boolean;
        del: boolean;
        description: string | null;
      }>(`
        select c.relname::text as name, c.relkind::text as relkind,
               has_table_privilege('authenticated', c.oid, 'SELECT') as sel,
               has_table_privilege('authenticated', c.oid, 'INSERT') as ins,
               has_table_privilege('authenticated', c.oid, 'UPDATE') as upd,
               has_table_privilege('authenticated', c.oid, 'DELETE') as del,
               obj_description(c.oid, 'pg_class') as description
          from pg_class c
          join pg_namespace n on n.oid = c.relnamespace
         where n.nspname = 'public'
           and c.relkind in ('r', 'p', 'v', 'm')
           and not exists (select 1 from pg_depend d where d.objid = c.oid and d.deptype = 'e')
      `),
      this.db.query<{
        rel: string;
        name: string;
        type: string;
        cast_type: string;
        nullable: boolean;
        has_default: boolean;
        generated: boolean;
        enum_values: string[] | null;
      }>(`
        select c.relname::text as rel, a.attname::text as name,
               format_type(a.atttypid, a.atttypmod) as type,
               format_type(a.atttypid, null) as cast_type,
               not a.attnotnull as nullable,
               (a.atthasdef or a.attidentity <> '') as has_default,
               (a.attgenerated <> '') as generated,
               (select array_agg(e.enumlabel::text order by e.enumsortorder) from pg_enum e where e.enumtypid = a.atttypid) as enum_values
          from pg_attribute a
          join pg_class c on c.oid = a.attrelid
          join pg_namespace n on n.oid = c.relnamespace
         where n.nspname = 'public' and c.relkind in ('r', 'p', 'v', 'm')
           and a.attnum > 0 and not a.attisdropped
         order by c.relname, a.attnum
      `),
      this.db.query<{ rel: string; columns: string[] }>(`
        select c.relname::text as rel,
               array_agg(a.attname::text order by array_position(i.indkey::int2[], a.attnum)) as columns
          from pg_index i
          join pg_class c on c.oid = i.indrelid
          join pg_namespace n on n.oid = c.relnamespace
          join pg_attribute a on a.attrelid = c.oid and a.attnum = any(i.indkey)
         where n.nspname = 'public' and i.indisprimary
         group by c.relname
      `),
      this.db.query<{ name: string; tbl: string; columns: string[]; ref_tbl: string; ref_columns: string[] }>(`
        select con.conname::text as name, c.relname::text as tbl, rc.relname::text as ref_tbl,
               array(select a.attname::text from unnest(con.conkey) with ordinality k(n, o)
                       join pg_attribute a on a.attrelid = con.conrelid and a.attnum = k.n order by k.o) as columns,
               array(select a.attname::text from unnest(con.confkey) with ordinality k(n, o)
                       join pg_attribute a on a.attrelid = con.confrelid and a.attnum = k.n order by k.o) as ref_columns
          from pg_constraint con
          join pg_class c on c.oid = con.conrelid
          join pg_namespace n on n.oid = c.relnamespace
          join pg_class rc on rc.oid = con.confrelid
          join pg_namespace rn on rn.oid = rc.relnamespace
         where con.contype = 'f' and n.nspname = 'public' and rn.nspname = 'public'
      `),
      this.db.query<{
        oid: number;
        name: string;
        arg_names: string[] | null;
        arg_types: string[];
        arg_modes: string[] | null;
        n_defaults: number;
        returns: string;
        returns_set: boolean;
        ret_kind: string;
        volatility: string;
        anon: boolean;
        description: string | null;
      }>(`
        select p.oid::int as oid, p.proname::text as name, p.proargnames::text[] as arg_names,
               array(select format_type(t, null) from unnest(coalesce(p.proallargtypes, p.proargtypes::oid[])) t) as arg_types,
               p.proargmodes::text[] as arg_modes, p.pronargdefaults as n_defaults,
               pg_get_function_result(p.oid) as returns, p.proretset as returns_set,
               rt.typtype::text as ret_kind, p.provolatile::text as volatility,
               has_function_privilege('anon', p.oid, 'EXECUTE') as anon,
               obj_description(p.oid, 'pg_proc') as description
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
          join pg_type rt on rt.oid = p.prorettype
         where n.nspname = 'public'
           and p.prokind = 'f'
           and p.prorettype not in ('trigger'::regtype, 'event_trigger'::regtype, 'internal'::regtype)
           and has_function_privilege('authenticated', p.oid, 'EXECUTE')
           and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
      `),
    ]);

    const relations = new Map<string, RelationInfo>();
    for (const r of relRows) {
      if (!r.sel && !r.ins && !r.upd && !r.del) continue;
      relations.set(r.name, {
        name: r.name,
        kind: r.relkind === 'v' || r.relkind === 'm' ? 'view' : 'table',
        module: moduleOfResource(r.name),
        columns: [],
        columnMap: new Map(),
        primaryKey: [],
        outgoing: [],
        incoming: [],
        softDelete: false,
        privileges: { select: r.sel, insert: r.ins, update: r.upd, delete: r.del },
        description: r.description ?? undefined,
      });
    }
    for (const c of colRows) {
      const rel = relations.get(c.rel);
      if (!rel) continue;
      const col: ColumnInfo = {
        name: c.name,
        type: c.type,
        castType: c.cast_type,
        nullable: c.nullable,
        hasDefault: c.has_default,
        generated: c.generated,
        enumValues: c.enum_values ?? undefined,
      };
      rel.columns.push(col);
      rel.columnMap.set(col.name, col);
    }
    for (const rel of relations.values()) {
      rel.softDelete = rel.columnMap.has('deleted_at');
    }
    for (const pk of pkRows) {
      const rel = relations.get(pk.rel);
      if (rel) rel.primaryKey = pk.columns;
    }
    // Views have no PK; treat an `id` column as the identifier.
    for (const rel of relations.values()) {
      if (!rel.primaryKey.length && rel.columnMap.has('id')) rel.primaryKey = ['id'];
    }
    for (const fk of fkRows) {
      const info: ForeignKey = {
        name: fk.name,
        table: fk.tbl,
        columns: fk.columns,
        refTable: fk.ref_tbl,
        refColumns: fk.ref_columns,
      };
      relations.get(fk.tbl)?.outgoing.push(info);
      relations.get(fk.ref_tbl)?.incoming.push(info);
    }

    const functions = new Map<string, FunctionInfo[]>();
    for (const f of fnRows) {
      const modes = f.arg_modes ?? f.arg_types.map(() => 'i');
      const inputs = f.arg_types
        .map((type, i) => ({ type, name: f.arg_names?.[i] ?? '', mode: modes[i] }))
        .filter((a) => a.mode === 'i' || a.mode === 'b' || a.mode === 'v');
      const firstDefault = inputs.length - f.n_defaults;
      const info: FunctionInfo = {
        name: f.name,
        module: moduleOfFunction(f.name),
        oid: f.oid,
        args: inputs.map((a, i) => ({ name: a.name, type: a.type, hasDefault: i >= firstDefault })),
        returns: f.returns,
        returnsSet: f.returns_set,
        returnsComposite: f.ret_kind === 'c' || f.ret_kind === 'p' || /^TABLE\(/i.test(f.returns),
        volatility: f.volatility === 'i' ? 'immutable' : f.volatility === 's' ? 'stable' : 'volatile',
        anonCallable: f.anon && this.anonAllow.has(f.name),
        description: f.description ?? undefined,
      };
      functions.set(f.name, [...(functions.get(f.name) ?? []), info]);
    }

    this.relations = relations;
    this.functions = functions;
    this.loadedAt = new Date();
    this.logger.log(`schema loaded: ${relations.size} resources, ${fnRows.length} functions`);
  }

  summary() {
    const byModule = Object.fromEntries(
      MODULES.map((m) => [
        m,
        {
          resources: this.listRelations().filter((r) => r.module === m).length,
          functions: this.listFunctions().filter((f) => f.module === m).length,
        },
      ]),
    );
    return { loadedAt: this.loadedAt, modules: byModule };
  }
}
