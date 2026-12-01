import { Controller, Headers, Query, Sse, UnauthorizedException } from '@nestjs/common';
import { ApiOperation, ApiQuery, ApiTags } from '@nestjs/swagger';
import { Observable } from 'rxjs';
import { Public } from '../common/decorators/public.decorator';
import { TokenService } from '../auth/token.service';
import { RealtimeService } from './realtime.service';

@ApiTags('realtime')
@Controller('realtime')
export class RealtimeController {
  constructor(
    private readonly realtime: RealtimeService,
    private readonly tokens: TokenService,
  ) {}

  @Public()
  @Sse('stream')
  @ApiOperation({
    summary: 'Server-Sent Events stream of row changes',
    description:
      'Events: `change` { table, event, id, tenant_id, user_id, at } for rows of your company (notifications: only yours); `ping` every 25 s. ' +
      'EventSource cannot send headers, so pass the access token as `access_token`. Re-read changed rows through the REST API.',
  })
  @ApiQuery({ name: 'access_token', required: false })
  @ApiQuery({ name: 'tables', required: false, description: 'Comma-separated, e.g. notifications,incident_dispatches' })
  async stream(
    @Query('access_token') token: string | undefined,
    @Query('tables') tables: string | undefined,
    @Headers('authorization') authorization: string | undefined,
  ): Promise<Observable<MessageEvent>> {
    const raw = token ?? (authorization?.startsWith('Bearer ') ? authorization.slice(7) : undefined);
    if (!raw) throw new UnauthorizedException('Sign in first');
    const user = this.tokens.verifyAccessToken(raw);
    const list = tables?.split(',').map((t) => t.trim()).filter((t) => /^[a-z_]+$/.test(t)) ?? null;
    return this.realtime.subscribe(user.id, list);
  }
}
