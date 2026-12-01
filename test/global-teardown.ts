import { rmSync } from 'node:fs';

export default async function globalTeardown() {
  const pg = (globalThis as Record<string, unknown>).__E2E_PG__ as { stop: () => Promise<void> } | undefined;
  await pg?.stop();
  if (process.env.E2E_DATA_DIR) rmSync(process.env.E2E_DATA_DIR, { recursive: true, force: true });
}
