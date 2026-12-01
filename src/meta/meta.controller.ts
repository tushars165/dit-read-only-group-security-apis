import { Controller, ForbiddenException, Get, HttpCode, Param, Post, Req } from '@nestjs/common';
import { ApiBearerAuth, ApiOperation, ApiTags } from '@nestjs/swagger';
import { AuthedRequest } from '../common/decorators/actor.decorator';
import { SchemaService } from '../database/schema.service';
import { MODULE_DESCRIPTIONS, MODULES } from '../registry/registry';

@ApiTags('schema')
@ApiBearerAuth()
@Controller('schema')
export class MetaController {
  constructor(private readonly schema: SchemaService) {}

  @Get()
  @ApiOperation({ summary: 'API modules with their resources and functions' })
  modules() {
    return MODULES.map((m) => ({
      module: m,
      description: MODULE_DESCRIPTIONS[m],
      resources: this.schema.listRelations().filter((r) => r.module === m).map((r) => r.name),
      functions: this.schema.listFunctions().filter((f) => f.module === m).map((f) => f.name),
    }));
  }

  @Get('resources/:name')
  @ApiOperation({ summary: 'Columns, keys, relationships and allowed operations of one resource' })
  resource(@Param('name') name: string) {
    const r = this.schema.relation(name);
    return {
      name: r.name,
      module: r.module,
      kind: r.kind,
      path: `/${r.module}/${r.name}`,
      primaryKey: r.primaryKey,
      softDelete: r.softDelete,
      operations: r.privileges,
      columns: r.columns.map(({ name, type, nullable, hasDefault, generated, enumValues }) => ({ name, type, nullable, hasDefault, generated, enumValues })),
      belongsTo: r.outgoing.map((fk) => ({ constraint: fk.name, columns: fk.columns, references: fk.refTable, refColumns: fk.refColumns })),
      hasMany: r.incoming.map((fk) => ({ constraint: fk.name, resource: fk.table, columns: fk.columns })),
    };
  }

  @Get('functions/:name')
  @ApiOperation({ summary: 'Signature(s) of one function' })
  fn(@Param('name') name: string) {
    return this.schema.functionOverloads(name).map((f) => ({ ...f, path: `/${f.module}/rpc/${f.name}` }));
  }

  @Post('reload')
  @HttpCode(200)
  @ApiOperation({ summary: 'Re-read the database catalogue (service key only), e.g. after running migrations' })
  async reload(@Req() req: AuthedRequest) {
    if (!req.isService) throw new ForbiddenException('Service key required');
    await this.schema.load();
    return this.schema.summary();
  }
}
