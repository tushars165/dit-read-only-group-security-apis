import { Controller, ForbiddenException, Get, HttpCode, NotFoundException, Param, Post, Req } from '@nestjs/common';
import { ApiOperation, ApiSecurity, ApiTags } from '@nestjs/swagger';
import { AuthedRequest } from '../common/decorators/actor.decorator';
import { DatabaseService } from '../database/database.service';
import { SchedulerService } from './scheduler.service';

@ApiTags('jobs')
@ApiSecurity('service-key')
@Controller('jobs')
export class SchedulerController {
  constructor(
    private readonly scheduler: SchedulerService,
    private readonly db: DatabaseService,
  ) {}

  private assertService(req: AuthedRequest) {
    if (!req.isService) throw new ForbiddenException('Service key required');
  }

  @Get()
  @ApiOperation({ summary: 'Background jobs with their last run (service key only)' })
  list(@Req() req: AuthedRequest) {
    this.assertService(req);
    return this.scheduler.jobs();
  }

  @Post(':name/run')
  @HttpCode(200)
  @ApiOperation({ summary: 'Run a background job now (service key only)' })
  async run(@Req() req: AuthedRequest, @Param('name') name: string) {
    this.assertService(req);
    const rows = await this.db.query('select jobid::text, jobname, schedule, command from cron.job where jobname = $1', [name]);
    if (!rows[0]) throw new NotFoundException(`Unknown job "${name}"`);
    await this.scheduler.run(rows[0], new Date());
    return (await this.scheduler.jobs()).find((j) => j.jobname === name);
  }
}
