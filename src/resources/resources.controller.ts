import { Controller, Delete, Get, Param, Patch, Post, Put } from '@nestjs/common';
import { ApiBearerAuth, ApiExcludeController } from '@nestjs/swagger';
import { DbActor } from '../common/auth-user';
import { Actor, RawBody, RawQuery } from '../common/decorators/actor.decorator';
import { ModuleNamePipe } from '../common/pipes/module-name.pipe';
import { SchemaService } from '../database/schema.service';
import { ResourcesService } from './resources.service';

type Query = Record<string, unknown>;

/**
 * CRUD for every table and view, as the signed-in user (RLS applies):
 *
 *   GET    /{module}/{resource}              list   (filters, select/embeds, order, paging, search)
 *   POST   /{module}/{resource}              create (object or array; upsert=true for upserts)
 *   PATCH  /{module}/{resource}?<filters>    update every matching row
 *   DELETE /{module}/{resource}?<filters>    delete/archive every matching row
 *   GET    /{module}/{resource}/{id}         read one
 *   PATCH  /{module}/{resource}/{id}         update one (PUT is an alias)
 *   DELETE /{module}/{resource}/{id}         delete one (archives when the resource has deleted_at; hard=true deletes)
 *   POST   /{module}/{resource}/{id}/restore un-archive
 *
 * Documented per resource in the OpenAPI spec (see docs/openapi.ts).
 */
@ApiExcludeController()
@ApiBearerAuth()
@Controller(':module/:resource')
export class ResourcesController {
  constructor(
    private readonly resources: ResourcesService,
    private readonly schema: SchemaService,
  ) {}

  private rel(module: string, resource: string) {
    return this.schema.relation(resource, module);
  }

  @Get()
  list(@Actor() actor: DbActor, @Param('module', ModuleNamePipe) module: string, @Param('resource') resource: string, @RawQuery() query: Query) {
    return this.resources.list(actor, this.rel(module, resource), query);
  }

  @Post()
  create(
    @Actor() actor: DbActor,
    @Param('module', ModuleNamePipe) module: string,
    @Param('resource') resource: string,
    @RawBody() body: unknown,
    @RawQuery() query: Query,
  ) {
    return this.resources.create(actor, this.rel(module, resource), body, query);
  }

  @Patch()
  updateMany(
    @Actor() actor: DbActor,
    @Param('module', ModuleNamePipe) module: string,
    @Param('resource') resource: string,
    @RawBody() body: unknown,
    @RawQuery() query: Query,
  ) {
    return this.resources.updateMany(actor, this.rel(module, resource), body, query);
  }

  @Delete()
  removeMany(@Actor() actor: DbActor, @Param('module', ModuleNamePipe) module: string, @Param('resource') resource: string, @RawQuery() query: Query) {
    return this.resources.removeMany(actor, this.rel(module, resource), query);
  }

  @Get(':id')
  get(
    @Actor() actor: DbActor,
    @Param('module', ModuleNamePipe) module: string,
    @Param('resource') resource: string,
    @Param('id') id: string,
    @RawQuery() query: Query,
  ) {
    return this.resources.get(actor, this.rel(module, resource), id, query);
  }

  @Patch(':id')
  update(
    @Actor() actor: DbActor,
    @Param('module', ModuleNamePipe) module: string,
    @Param('resource') resource: string,
    @Param('id') id: string,
    @RawBody() body: unknown,
    @RawQuery() query: Query,
  ) {
    return this.resources.update(actor, this.rel(module, resource), id, body, query);
  }

  @Put(':id')
  replace(
    @Actor() actor: DbActor,
    @Param('module', ModuleNamePipe) module: string,
    @Param('resource') resource: string,
    @Param('id') id: string,
    @RawBody() body: unknown,
    @RawQuery() query: Query,
  ) {
    return this.resources.update(actor, this.rel(module, resource), id, body, query);
  }

  @Delete(':id')
  remove(
    @Actor() actor: DbActor,
    @Param('module', ModuleNamePipe) module: string,
    @Param('resource') resource: string,
    @Param('id') id: string,
    @RawQuery() query: Query,
  ) {
    return this.resources.remove(actor, this.rel(module, resource), id, query);
  }

  @Post(':id/restore')
  restore(
    @Actor() actor: DbActor,
    @Param('module', ModuleNamePipe) module: string,
    @Param('resource') resource: string,
    @Param('id') id: string,
    @RawQuery() query: Query,
  ) {
    return this.resources.restore(actor, this.rel(module, resource), id, query);
  }
}
