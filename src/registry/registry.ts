import generated from './registry.generated.json';

/**
 * API modules. Every table, view and database function belongs to exactly one;
 * it becomes part of the URL: /api/v1/{module}/{resource} and
 * /api/v1/{module}/rpc/{function}.
 */
export const MODULES = [
  'core',
  'settings',
  'notifications',
  'workforce',
  'operations',
  'invoicing',
  'recruitment',
  'learning',
  'assessments',
] as const;
export type ModuleName = (typeof MODULES)[number];

export const MODULE_DESCRIPTIONS: Record<ModuleName, string> = {
  core: 'Tenants, profiles, roles, permissions, user roles, audit log, feedback',
  settings: 'Companies, locations (branches), themes, timezones',
  notifications: 'In-app notifications and notification preferences',
  workforce: 'Employees, onboarding, documents, attendance, leave, shifts & scheduling, roster rules, payroll',
  operations:
    'Clients, sites, security posts & officers, guard tours, checkpoints & patrols, incidents & dispatch, fleet & GPS, vendors, assets, inventory, work orders, inspections, SLA, facility alerts, analytics',
  invoicing: 'Billing contracts & rates, billable items, invoices, payments, aging, margin, client portal',
  recruitment: 'Job openings, candidates, applications, pipeline, interviews & scorecards, offers, checks, EEO',
  learning: 'Courses, lessons, enrollments, progress, certificates, assignment rules',
  assessments: 'Assessment forms, questions, submissions, grading',
};

const resourceModules = new Map<string, string>(generated.resources.map((r) => [r.name, r.module]));
const functionModules = new Map<string, string>(generated.functions.map((f) => [f.name, f.module]));

export const isModule = (value: string): value is ModuleName => (MODULES as readonly string[]).includes(value);

/** Module of a table/view; relations added after the registry was generated land in `core`. */
export const moduleOfResource = (name: string) => resourceModules.get(name) ?? 'core';
export const moduleOfFunction = (name: string) => functionModules.get(name) ?? 'core';
