import { INestApplication, Logger, ValidationPipe } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { NestExpressApplication } from '@nestjs/platform-express';
import { SwaggerModule } from '@nestjs/swagger';
import compression from 'compression';
import helmet from 'helmet';
import { AppConfig } from './config/configuration';
import { DatabaseService } from './database/database.service';
import { runMigrations } from './database/migrator';
import { SchemaService } from './database/schema.service';
import { buildOpenApi, splitByModule, SWAGGER_UI_OPTIONS } from './docs/openapi';

/** Shared by main.ts and the e2e tests. */
export async function configureApp(app: NestExpressApplication): Promise<INestApplication> {
  const config = app.get(ConfigService<AppConfig, true>);
  const logger = new Logger('Bootstrap');
  const prefix = config.get('apiPrefix', { infer: true });

  if (config.get('trustProxy', { infer: true })) app.set('trust proxy', 1);
  app.use(
    helmet({
      crossOriginResourcePolicy: { policy: 'cross-origin' },
      // Plain-HTTP deployments (e.g. http://<lan-ip>:3000/docs) must not be forced to https.
      contentSecurityPolicy: { directives: { upgradeInsecureRequests: null } },
    }),
  );
  app.use(compression({ filter: (req, res) => !String(res.getHeader('Content-Type') ?? '').includes('text/event-stream') && compression.filter(req, res) }));
  app.useBodyParser('json', { limit: '5mb' });
  app.enableCors({
    origin: config.get('corsOrigins', { infer: true }),
    credentials: true,
    exposedHeaders: ['Content-Disposition'],
  });
  app.setGlobalPrefix(prefix);
  app.useGlobalPipes(new ValidationPipe({ whitelist: true, forbidNonWhitelisted: true, transform: true }));
  app.enableShutdownHooks();

  const db = app.get(DatabaseService);
  if (config.get('database', { infer: true }).migrateOnStart) {
    const applied = await runMigrations(db.pool, config.get('database', { infer: true }), (m) => logger.log(m));
    logger.log(applied.length ? `${applied.length} migration(s) applied` : 'database schema is up to date');
  }
  const schema = app.get(SchemaService);
  await schema.load();

  if (config.get('swagger', { infer: true }).enabled) {
    const document = buildOpenApi(app, schema, prefix);
    // One definition per module (dropdown at the top of /docs), plus the full document.
    const modules = splitByModule(document);
    const http = app.getHttpAdapter();
    for (const m of modules) {
      http.get(`/docs/${m.key}.json`, (_req: unknown, res: unknown) => http.reply(res, m.document, 200));
    }
    SwaggerModule.setup('docs', app, document, {
      jsonDocumentUrl: 'docs/openapi.json',
      customSiteTitle: 'DITS Security API',
      explorer: true,
      swaggerOptions: {
        ...SWAGGER_UI_OPTIONS,
        urls: modules.map((m) => ({ url: `/docs/${m.key}.json`, name: m.title })),
        'urls.primaryName': modules[0]?.title,
      },
    });
  }
  return app;
}
