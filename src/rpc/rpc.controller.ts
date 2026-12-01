import { Controller, Get, HttpCode, Param, Post, Res } from '@nestjs/common';
import { ApiBearerAuth, ApiExcludeController } from '@nestjs/swagger';
import { Response } from 'express';
import { DbActor } from '../common/auth-user';
import { Actor, RawBody, RawQuery } from '../common/decorators/actor.decorator';
import { OptionalAuth } from '../common/decorators/public.decorator';
import { ModuleNamePipe } from '../common/pipes/module-name.pipe';
import { RpcService } from './rpc.service';

type Query = Record<string, unknown>;

/**
 * Business operations (database functions):
 *   POST /{module}/rpc/{function}   body: { "p_arg": value, ... }
 *   GET  /{module}/rpc/{function}?p_arg=value   (read-only functions only)
 *   POST /rpc/{function}            (any module)
 * The response body is the function's result as JSON (including scalars
 * such as `true` or `null`). Documented per function in the OpenAPI spec.
 */
@ApiExcludeController()
@ApiBearerAuth()
@OptionalAuth()
@Controller()
export class RpcController {
  constructor(private readonly rpc: RpcService) {}

  private static send(res: Response, result: unknown) {
    res.json(result ?? null);
  }

  @Post('rpc/:fn')
  @HttpCode(200)
  async callAny(@Actor() actor: DbActor, @Param('fn') fn: string, @RawBody() body: unknown, @Res() res: Response) {
    RpcController.send(res, await this.rpc.call(actor, fn, body));
  }

  @Get('rpc/:fn')
  async readAny(@Actor() actor: DbActor, @Param('fn') fn: string, @RawQuery() query: Query, @Res() res: Response) {
    RpcController.send(res, await this.rpc.call(actor, fn, query, { readOnly: true }));
  }

  @Post(':module/rpc/:fn')
  @HttpCode(200)
  async call(
    @Actor() actor: DbActor,
    @Param('module', ModuleNamePipe) module: string,
    @Param('fn') fn: string,
    @RawBody() body: unknown,
    @Res() res: Response,
  ) {
    RpcController.send(res, await this.rpc.call(actor, fn, body, { module }));
  }

  @Get(':module/rpc/:fn')
  async read(
    @Actor() actor: DbActor,
    @Param('module', ModuleNamePipe) module: string,
    @Param('fn') fn: string,
    @RawQuery() query: Query,
    @Res() res: Response,
  ) {
    RpcController.send(res, await this.rpc.call(actor, fn, query, { module, readOnly: true }));
  }
}
