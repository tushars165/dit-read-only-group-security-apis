import { resolve } from 'node:path';

const bool = (value: string | undefined, fallback: boolean) =>
  value === undefined || value === '' ? fallback : /^(1|true|yes|on)$/i.test(value);
const int = (value: string | undefined, fallback: number) => {
  const n = Number.parseInt(value ?? '', 10);
  return Number.isFinite(n) ? n : fallback;
};
const list = (value: string | undefined, fallback: string[] = []) =>
  value === undefined ? fallback : value.split(',').map((v) => v.trim()).filter(Boolean);

export interface AppConfig {
  env: string;
  port: number;
  apiPrefix: string;
  publicUrl: string;
  appUrl: string;
  corsOrigins: string[];
  trustProxy: boolean;
  database: {
    url: string;
    poolMax: number;
    ssl: boolean;
    statementTimeoutMs: number;
    migrateOnStart: boolean;
    appMigrationsDir: string;
    apiMigrationsDir: string;
    bootstrapDir: string;
    seedFile: string;
  };
  auth: {
    jwtSecret: string;
    jwtIssuer: string;
    accessTtlSeconds: number;
    refreshTtlDays: number;
    requireEmailConfirmation: boolean;
    minPasswordLength: number;
    bcryptRounds: number;
  };
  serviceApiKey: string;
  anonRpcAllowlist: string[];
  storage: {
    dir: string;
    signingSecret: string;
    maxUploadBytes: number;
  };
  mail: {
    smtpUrl: string;
    from: string;
  };
  scheduler: {
    enabled: boolean;
  };
  throttle: {
    ttlMs: number;
    limit: number;
    authLimit: number;
  };
  swagger: {
    enabled: boolean;
  };
}

export default (): AppConfig => {
  const env = process.env.NODE_ENV ?? 'development';
  const root = resolve(__dirname, '../..');
  const jwtSecret = process.env.JWT_SECRET ?? '';
  const port = int(process.env.PORT, 3000);
  return {
    env,
    port,
    apiPrefix: process.env.API_PREFIX ?? 'api/v1',
    publicUrl: (process.env.PUBLIC_URL ?? `http://localhost:${port}`).replace(/\/$/, ''),
    appUrl: (process.env.APP_URL ?? 'http://localhost:8080').replace(/\/$/, ''),
    corsOrigins: list(process.env.CORS_ORIGINS, ['http://localhost:8080', 'http://localhost:5173']),
    trustProxy: bool(process.env.TRUST_PROXY, false),
    database: {
      url: process.env.DATABASE_URL ?? 'postgres://postgres:postgres@localhost:5432/dits',
      poolMax: int(process.env.DB_POOL_MAX, 20),
      ssl: bool(process.env.DB_SSL, false),
      statementTimeoutMs: int(process.env.DB_STATEMENT_TIMEOUT_MS, 30000),
      migrateOnStart: bool(process.env.DB_MIGRATE_ON_START, true),
      appMigrationsDir: resolve(root, process.env.APP_MIGRATIONS_DIR ?? 'db/app-migrations'),
      apiMigrationsDir: resolve(root, process.env.API_MIGRATIONS_DIR ?? 'db/migrations'),
      bootstrapDir: resolve(root, 'db/bootstrap'),
      seedFile: resolve(root, process.env.DB_SEED_FILE ?? 'db/seed.sql'),
    },
    auth: {
      jwtSecret,
      jwtIssuer: process.env.JWT_ISSUER ?? 'dits-security-api',
      accessTtlSeconds: int(process.env.JWT_ACCESS_TTL_SECONDS, 3600),
      refreshTtlDays: int(process.env.JWT_REFRESH_TTL_DAYS, 30),
      requireEmailConfirmation: bool(process.env.AUTH_REQUIRE_EMAIL_CONFIRMATION, false),
      minPasswordLength: int(process.env.AUTH_MIN_PASSWORD_LENGTH, 8),
      bcryptRounds: int(process.env.AUTH_BCRYPT_ROUNDS, 10),
    },
    serviceApiKey: process.env.SERVICE_API_KEY ?? '',
    anonRpcAllowlist: list(process.env.ANON_RPC_ALLOWLIST, ['signups_join_existing_company']),
    storage: {
      dir: resolve(root, process.env.STORAGE_DIR ?? 'storage'),
      signingSecret: process.env.STORAGE_SIGNING_SECRET ?? jwtSecret,
      maxUploadBytes: int(process.env.STORAGE_MAX_UPLOAD_BYTES, 100 * 1024 * 1024),
    },
    mail: {
      smtpUrl: process.env.SMTP_URL ?? '',
      from: process.env.MAIL_FROM ?? 'DITS Security <no-reply@localhost>',
    },
    scheduler: {
      enabled: bool(process.env.SCHEDULER_ENABLED, true),
    },
    throttle: {
      ttlMs: int(process.env.THROTTLE_TTL_MS, 60000),
      limit: int(process.env.THROTTLE_LIMIT, 600),
      authLimit: int(process.env.THROTTLE_AUTH_LIMIT, 20),
    },
    swagger: {
      enabled: bool(process.env.SWAGGER_ENABLED, env !== 'production'),
    },
  };
};

/** Fails fast on settings that would make the API insecure. */
export function validateEnv(raw: Record<string, unknown>): Record<string, unknown> {
  const secret = String(raw.JWT_SECRET ?? '');
  if (secret.length < 32) {
    throw new Error('JWT_SECRET must be set to a random string of at least 32 characters');
  }
  if (!raw.DATABASE_URL) {
    throw new Error('DATABASE_URL must be set');
  }
  return raw;
}
