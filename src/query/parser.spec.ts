import { BadRequestException } from '@nestjs/common';
import { parseCondition, parseLogic, parseOrder, parseQuery, parseSelect, splitTopLevel } from './parser';

describe('query parser', () => {
  it('splits on top-level commas only', () => {
    expect(splitTopLevel('a,b(c,d),e')).toEqual(['a', 'b(c,d)', 'e']);
    expect(() => splitTopLevel('a,b(c')).toThrow(BadRequestException);
  });

  it('parses columns, aliases, json paths and nested embeds', () => {
    expect(parseSelect('*,client:clients(id,name),site:sites!inner(name,zone:zones!zones_floor_fk(name)),meta->>kind')).toEqual([
      { kind: 'column', name: '*' },
      { kind: 'embed', target: 'clients', alias: 'client', hint: undefined, inner: false, select: [
        { kind: 'column', name: 'id', alias: undefined, jsonPath: undefined },
        { kind: 'column', name: 'name', alias: undefined, jsonPath: undefined },
      ] },
      { kind: 'embed', target: 'sites', alias: 'site', hint: undefined, inner: true, select: [
        { kind: 'column', name: 'name', alias: undefined, jsonPath: undefined },
        { kind: 'embed', target: 'zones', alias: 'zone', hint: 'zones_floor_fk', inner: false, select: [{ kind: 'column', name: 'name', alias: undefined, jsonPath: undefined }] },
      ] },
      { kind: 'column', name: 'meta', alias: undefined, jsonPath: [{ op: '->>', key: 'kind' }] },
    ]);
  });

  it('rejects identifiers that are not plain names', () => {
    expect(() => parseSelect('name;drop table x')).toThrow(BadRequestException);
    expect(() => parseSelect('a:"b"')).toThrow(BadRequestException);
    expect(() => parseOrder('name desc')).toThrow(BadRequestException);
    expect(() => parseCondition('x)--', 'eq.1')).toThrow(BadRequestException);
  });

  it('parses operators, negation, lists and shorthand eq', () => {
    expect(parseCondition('status', 'eq.active')).toMatchObject({ op: 'eq', value: 'active', negate: false });
    expect(parseCondition('status', 'not.in.(a,"b,c")')).toMatchObject({ op: 'in', value: ['a', 'b,c'], negate: true });
    expect(parseCondition('deleted_at', 'is.null')).toMatchObject({ op: 'is', value: 'null' });
    expect(parseCondition('email', 'a.b@example.com')).toMatchObject({ op: 'eq', value: 'a.b@example.com' });
    expect(parseCondition('body', 'fts(english).guard')).toMatchObject({ op: 'fts', ftsConfig: 'english', value: 'guard' });
    expect(() => parseCondition('x', 'is.maybe')).toThrow(BadRequestException);
  });

  it('parses nested and/or groups', () => {
    const logic = parseLogic('or', '(name.ilike.*x*,and(a.gt.1,b.not.eq.2))');
    expect(logic.kind).toBe('or');
    expect(logic.items[1]).toMatchObject({ kind: 'and', items: [{ column: 'a', op: 'gt' }, { column: 'b', op: 'eq', negate: true }] });
  });

  it('parses order terms', () => {
    expect(parseOrder('created_at.desc.nullslast,name')).toEqual([
      { column: 'created_at', direction: 'desc', nulls: 'last' },
      { column: 'name', direction: 'asc' },
    ]);
  });

  it('builds paging from page/pageSize and caps limit', () => {
    expect(parseQuery({ page: '3', pageSize: '25' })).toMatchObject({ limit: 25, offset: 50 });
    expect(parseQuery({ limit: '50000' }).limit).toBe(1000);
    expect(() => parseQuery({ limit: '-1' })).toThrow(BadRequestException);
  });

  it('treats unknown keys as filters and reserved keys as options', () => {
    const q = parseQuery({ status: 'eq.open', select: 'id', includeDeleted: 'true', search: 'gate' });
    expect(q.where.items).toHaveLength(1);
    expect(q.includeDeleted).toBe(true);
    expect(q.search).toEqual({ term: 'gate', columns: undefined });
  });
});
