import 'dotenv/config';
import { Logger } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { NestFactory } from '@nestjs/core';
import { NestExpressApplication } from '@nestjs/platform-express';
import { AppModule } from './app.module';
import { configureApp } from './bootstrap';
import { AppConfig } from './config/configuration';

async function main() {
  const app = await NestFactory.create<NestExpressApplication>(AppModule, { bufferLogs: false });
  await configureApp(app);
  const config = app.get(ConfigService<AppConfig, true>);
  const port = config.get('port', { infer: true });
  await app.listen(port);
  const url = config.get('publicUrl', { infer: true });
  Logger.log(`API ready at ${url}/${config.get('apiPrefix', { infer: true })}`, 'Bootstrap');
  if (config.get('swagger', { infer: true }).enabled) Logger.log(`API docs at ${url}/docs`, 'Bootstrap');
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
