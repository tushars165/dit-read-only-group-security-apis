export interface ColumnInfo {
  name: string;
  /** Postgres type as format_type() prints it, e.g. `uuid`, `text[]`, `numeric(12,2)`. */
  type: string;
  /** Base type name without modifiers, used for casts, e.g. `numeric`, `text[]`. */
  castType: string;
  nullable: boolean;
  hasDefault: boolean;
  generated: boolean;
  /** Allowed values when the column is an enum. */
  enumValues?: string[];
}

export interface ForeignKey {
  name: string;
  /** Table holding the FK columns. */
  table: string;
  columns: string[];
  /** Referenced table. */
  refTable: string;
  refColumns: string[];
}

export interface RelationInfo {
  name: string;
  kind: 'table' | 'view';
  module: string;
  columns: ColumnInfo[];
  columnMap: Map<string, ColumnInfo>;
  primaryKey: string[];
  /** FKs where this relation holds the FK columns (many-to-one). */
  outgoing: ForeignKey[];
  /** FKs on other relations pointing at this one (one-to-many). */
  incoming: ForeignKey[];
  softDelete: boolean;
  privileges: { select: boolean; insert: boolean; update: boolean; delete: boolean };
  description?: string;
}

export interface FunctionArg {
  name: string;
  type: string;
  hasDefault: boolean;
}

export interface FunctionInfo {
  name: string;
  module: string;
  oid: number;
  args: FunctionArg[];
  returns: string;
  /** set-returning (returns setof / table) */
  returnsSet: boolean;
  /** returns a composite row (table/record/row type) rather than a scalar */
  returnsComposite: boolean;
  volatility: 'immutable' | 'stable' | 'volatile';
  anonCallable: boolean;
  description?: string;
}
