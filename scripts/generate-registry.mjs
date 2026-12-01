#!/usr/bin/env node
// Scans the SQL migrations and writes src/registry/registry.generated.json:
// every table, view and database function with the API module it belongs to.
//
// The registry is metadata only (grouping, docs, descriptions). What a caller
// can actually read, write or execute is decided at runtime by Postgres
// (grants + row level security), so a stale registry can never widen access.
//
//   node scripts/generate-registry.mjs [migrationsDir]
import { readdirSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const migrationsDir = resolve(process.argv[2] ?? join(here, "../db/app-migrations"));
const outFile = join(here, "../src/registry/registry.generated.json");

// Ordered: first match wins.
const MODULE_RULES = [
  ["core", /^operations_audit_log$/],
  ["assessments", /^assessment/],
  ["learning", /^learning_/],
  ["recruitment", /^(candidates|candidate_|applications?|application_|interview|job_openings|offers|recruitment_)/],
  ["invoicing", /^(billing_|billable_|invoice|invoicing_|client_portal_)/],
  ["settings", /^(themes|seed_themes|branches|my_companies|switch_company|create_company|signups_join_existing_company|site_timezone|validate_timezone)$/],
  [
    "workforce",
    /^(employee|employees|attendance|leave_|shift|shifts|schedule_|payroll|roster_|departments|designations|license_types|seed_license_types|my_shifts|publish_shifts|save_shift|fill_shifts|generate_payroll|my_finalized_payroll|certify_duty_day|current_employee_id|link_signup_to_employee)/,
  ],
  [
    "operations",
    /^(operations_|clients|client_contacts|sites?|site_|my_sites|buildings|floors|zones|operational_areas|security_|officer|my_officer|ensure_officer|guard_tours?|tour_|checkpoint|route_checkpoints|patrol_|start_patrol|complete_patrol|is_my_patrol|qr_codes|rotate_checkpoint|record_checkpoint|sync_|task_completions|incident|log_incident|add_incident|dispatch|cancel_dispatch|update_dispatch|can_dispatch|next_incident|vehicle|drivers?|driver_|trips?|start_trip|end_trip|return_vehicle|gps_|record_gps|record_telemetry|fuel_logs|fleet_|maintenance_|duty_status|set_duty|vendors?|vendor_|contracts|assets?|asset_|inventory_|stock_|record_stock|transfer_stock|work_order|inspection|complete_inspection|sla_|facility_|evaluate_my_tenant|analytics_|distance_m|employee_patrols|my_tenant_hos)/,
  ],
  ["notifications", /^(notifications|notification_preferences|notify_user|set_notification_preference)$/],
  [
    "core",
    /^(tenants|profiles|organizations|roles|permissions|role_permissions|user_roles|app_feedback|operations_audit_log|current_tenant_id|has_permission|my_permissions|has_internal_access|can_grant_role|update_my_profile|workspace_user_stats|employee_for_login|handle_new_user|require_permission)/,
  ],
];

function moduleFor(name, file) {
  for (const [mod, re] of MODULE_RULES) if (re.test(name)) return mod;
  if (/learning|course/.test(file)) return "learning";
  if (/assessment/.test(file)) return "assessments";
  if (/recruitment/.test(file)) return "recruitment";
  if (/invoic/.test(file)) return "invoicing";
  if (/workforce|payroll|roster|shift/.test(file)) return "workforce";
  if (/operations|fleet|incident|checkpoint|guard_tour|officer|site|tour/.test(file)) return "operations";
  if (/settings/.test(file)) return "settings";
  return "core";
}

const strip = (sql) => sql.replace(/--[^\n]*/g, "");

const tables = new Map();
const views = new Map();
const functions = new Map();

const files = readdirSync(migrationsDir).filter((f) => f.endsWith(".sql")).sort();
for (const file of files) {
  const sql = strip(readFileSync(join(migrationsDir, file), "utf8"));

  for (const m of sql.matchAll(/create\s+table\s+(?:if\s+not\s+exists\s+)?public\.([a-z0-9_]+)/gi)) {
    const name = m[1].toLowerCase();
    if (!tables.has(name)) tables.set(name, { name, kind: "table", module: moduleFor(name, file), file });
  }
  for (const m of sql.matchAll(/drop\s+table\s+(?:if\s+exists\s+)?public\.([a-z0-9_]+)/gi)) tables.delete(m[1].toLowerCase());

  for (const m of sql.matchAll(/create\s+(?:or\s+replace\s+)?view\s+public\.([a-z0-9_]+)/gi)) {
    const name = m[1].toLowerCase();
    views.set(name, { name, kind: "view", module: moduleFor(name, file), file });
  }
  for (const m of sql.matchAll(/drop\s+view\s+(?:if\s+exists\s+)?public\.([a-z0-9_]+)/gi)) views.delete(m[1].toLowerCase());

  const fnRe = /create\s+(?:or\s+replace\s+)?function\s+public\.([a-z0-9_]+)\s*\(([\s\S]*?)\)\s*returns\s+([\s\S]*?)\s+(?:language|as|security|stable|immutable|volatile|set\s)/gi;
  for (const m of sql.matchAll(fnRe)) {
    const name = m[1].toLowerCase();
    const returns = m[3].replace(/\s+/g, " ").trim();
    // Look at the header (up to the body) for security definer / volatility.
    const tail = sql.slice(m.index, m.index + 600);
    const header = tail.slice(0, tail.search(/\$\$|\$[a-z_]+\$/i) + 1 || tail.length);
    functions.set(name, {
      name,
      module: moduleFor(name, file),
      file,
      args: m[2].replace(/\s+/g, " ").trim(),
      returns,
      trigger: /^trigger$/i.test(returns),
      securityDefiner: /security\s+definer/i.test(header),
      readOnly: /\b(stable|immutable)\b/i.test(header),
    });
  }
  for (const m of sql.matchAll(/drop\s+function\s+(?:if\s+exists\s+)?public\.([a-z0-9_]+)/gi)) {
    const name = m[1].toLowerCase();
    // Only a drop that isn't followed by a re-create in the same file removes it.
    const rest = sql.slice(m.index + m[0].length);
    if (!new RegExp(`create\\s+(?:or\\s+replace\\s+)?function\\s+public\\.${name}\\s*\\(`, "i").test(rest)) functions.delete(name);
  }
}

const byName = (a, b) => a.name.localeCompare(b.name);
const registry = {
  generatedFrom: "db/app-migrations",
  migrations: files.length,
  resources: [...tables.values(), ...views.values()].sort(byName),
  functions: [...functions.values()].filter((f) => !f.trigger).sort(byName),
};

mkdirSync(dirname(outFile), { recursive: true });
writeFileSync(outFile, JSON.stringify(registry, null, 2) + "\n");
const count = (list) =>
  list.reduce((acc, r) => ((acc[r.module] = (acc[r.module] ?? 0) + 1), acc), {});
console.log(`registry: ${registry.resources.length} resources, ${registry.functions.length} functions`);
console.log("resources by module", count(registry.resources));
console.log("functions by module", count(registry.functions));
