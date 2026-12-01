import { BadRequestException, Injectable, MethodNotAllowedException, UnauthorizedException } from '@nestjs/common';
import { DbActor } from '../common/auth-user';
import { DatabaseService } from '../database/database.service';
import { SchemaService } from '../database/schema.service';
import { FunctionInfo } from '../database/schema.types';
import { Params, q } from '../query/builder';

type Args = Record<string, unknown>;

/**
 * Calls the database's business functions (the same ones the app called via
 * supabase.rpc()) with named arguments, as the caller. Permission checks,
 * validation and side effects all live inside the functions.
 */
@Injectable()
export class RpcService {
  constructor(
    private readonly db: DatabaseService,
    private readonly schema: SchemaService,
  ) {}

  /** Picks the overload whose parameter names match the supplied arguments. */
  resolve(name: string, args: Args, module?: string): FunctionInfo {
    const overloads = this.schema.functionOverloads(name, module);
    const keys = Object.keys(args);
    const fits = overloads.filter(
      (f) => keys.every((k) => f.args.some((a) => a.name === k)) && f.args.every((a) => a.hasDefault || keys.includes(a.name)),
    );
    if (fits.length === 1) return fits[0];
    if (fits.length > 1) {
      // Prefer the overload using the most supplied args with the fewest extra params.
      return fits.sort((a, b) => a.args.length - b.args.length)[0];
    }
    const sigs = overloads.map((f) => `${f.name}(${f.args.map((a) => `${a.name}${a.hasDefault ? '?' : ''}: ${a.type}`).join(', ')})`);
    throw new BadRequestException(`Arguments don't match ${name}. Expected: ${sigs.join(' | ')}`);
  }

  async call(actor: DbActor, name: string, rawArgs: unknown, opts: { module?: string; readOnly?: boolean } = {}) {
    const args = this.normaliseArgs(rawArgs);
    const fn = this.resolve(name, args, opts.module);
    if (actor.kind === 'anon' && !fn.anonCallable) throw new UnauthorizedException('Sign in first');
    if (opts.readOnly && fn.volatility === 'volatile') {
      throw new MethodNotAllowedException(`${name} changes data; call it with POST`);
    }

    const params = new Params();
    const named = Object.entries(args).map(([key, value]) => {
      const arg = fn.args.find((a) => a.name === key)!;
      return `${q(arg.name)} => ${this.bind(arg.type, value, params)}`;
    });
    const call = `public.${q(fn.name)}(${named.join(', ')})`;

    return this.db.as(actor, async (db) => {
      if (fn.returns === 'void') {
        await db.query(`select ${call}`, params.values);
        return null;
      }
      if (fn.returnsComposite) {
        const { rows } = await db.query(`select * from ${call}`, params.values);
        if (fn.returnsSet) return rows;
        // A single composite that came back all-null means "no row".
        const row = rows[0];
        return row && Object.values(row).some((v) => v !== null) ? row : null;
      }
      const { rows } = await db.query(`select ${call} as result`, params.values);
      return fn.returnsSet ? rows.map((r) => r.result) : (rows[0]?.result ?? null);
    });
  }

  private normaliseArgs(raw: unknown): Args {
    if (raw === undefined || raw === null || raw === '') return {};
    if (typeof raw !== 'object' || Array.isArray(raw)) throw new BadRequestException('Arguments must be a JSON object of named parameters');
    return Object.fromEntries(Object.entries(raw as Args).filter(([, v]) => v !== undefined));
  }

  private bind(type: string, value: unknown, params: Params): string {
    if (value === null) return `null::${type}`;
    const isJson = type === 'jsonb' || type === 'json';
    if (isJson) {
      // GET query strings arrive as text; accept JSON text or a plain value.
      if (typeof value === 'string') {
        try {
          JSON.parse(value);
          return `${params.add(value)}::${type}`;
        } catch {
          return `${params.add(JSON.stringify(value))}::${type}`;
        }
      }
      return `${params.add(JSON.stringify(value))}::${type}`;
    }
    if (type.endsWith('[]')) {
      let list = value;
      if (typeof value === 'string') {
        try {
          list = JSON.parse(value);
        } catch {
          list = value.split(',').map((v) => v.trim()).filter(Boolean);
        }
      }
      if (!Array.isArray(list)) throw new BadRequestException(`Expected an array for a ${type} argument`);
      const element = type.slice(0, -2);
      const values = element === 'jsonb' || element === 'json' ? list.map((v) => JSON.stringify(v)) : list;
      return `${params.add(values)}::${type}`;
    }
    if (typeof value === 'object') return `${params.add(JSON.stringify(value))}::${type}`;
    return `${params.add(value)}::${type}`;
  }
}
