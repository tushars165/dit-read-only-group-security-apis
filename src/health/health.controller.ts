import { Controller, Get, ServiceUnavailableException } from '@nestjs/common';
import { ApiOperation, ApiTags } from '@nestjs/swagger';
import { SkipThrottle } from '@nestjs/throttler';
import { Public } from '../common/decorators/public.decorator';
import { DatabaseService } from '../database/database.service';
import { SchemaService } from '../database/schema.service';

@ApiTags('health')
@SkipThrottle()
@Public()
@Controller('health')
export class HealthController {
  constructor(
    private readonly db: DatabaseService,
    private readonly schema: SchemaService,
  ) {}

  @Get()
  @ApiOperation({ summary: 'Liveness + database readiness' })
  async check() {
    try {
      await this.db.query('select 1');
    } catch {
      throw new ServiceUnavailableException({ status: 'error', database: 'down' });
    }
    return { status: 'ok', database: 'up', schema: this.schema.ready ? 'loaded' : 'loading', time: new Date().toISOString() };
  }
}
