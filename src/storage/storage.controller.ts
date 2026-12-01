import {
  BadRequestException,
  Body,
  Controller,
  Delete,
  Get,
  HttpCode,
  Param,
  Post,
  Query,
  Res,
  StreamableFile,
  UploadedFile,
  UseInterceptors,
} from '@nestjs/common';
import { FileInterceptor } from '@nestjs/platform-express';
import { ApiBearerAuth, ApiBody, ApiConsumes, ApiOperation, ApiParam, ApiQuery, ApiTags } from '@nestjs/swagger';

const PathParam = () =>
  ApiParam({ name: 'path', required: true, description: 'Object path inside the bucket, e.g. `{tenant_id}/logo.png` (slashes allowed)', schema: { type: 'string' }, allowReserved: true } as never);
import { Response } from 'express';
import { DbActor } from '../common/auth-user';
import { Actor } from '../common/decorators/actor.decorator';
import { Public } from '../common/decorators/public.decorator';
import { StorageService } from './storage.service';

type Wildcard = string | string[];

const disposition = (filename: string, download: boolean) =>
  `${download ? 'attachment' : 'inline'}; filename*=UTF-8''${encodeURIComponent(filename)}`;

@ApiTags('storage')
@ApiBearerAuth()
@Controller('storage')
export class StorageController {
  constructor(private readonly storage: StorageService) {}

  private async send(res: Response, file: Awaited<ReturnType<StorageService['download']>>, download: boolean) {
    res.set({
      'Content-Type': file.mimetype,
      'Content-Length': String(file.size),
      'Content-Disposition': disposition(file.filename, download),
      'X-Content-Type-Options': 'nosniff',
      'Cache-Control': 'private, max-age=60',
    });
    return new StreamableFile(file.stream);
  }

  @Get('buckets')
  @ApiOperation({ summary: 'List buckets with their size and type limits' })
  buckets() {
    return this.storage.listBuckets();
  }

  @Post(':bucket/upload')
  @ApiOperation({ summary: 'Upload a file', description: 'multipart/form-data with `file` and `path` (e.g. `{tenant_id}/{record_id}/name.pdf`). The bucket\'s policies decide who may write where.' })
  @ApiConsumes('multipart/form-data')
  @ApiBody({
    schema: {
      type: 'object',
      required: ['file', 'path'],
      properties: { file: { type: 'string', format: 'binary' }, path: { type: 'string' }, upsert: { type: 'boolean' } },
    },
  })
  @UseInterceptors(FileInterceptor('file', { limits: { fileSize: Number(process.env.STORAGE_MAX_UPLOAD_BYTES ?? 100 * 1024 * 1024) } }))
  upload(
    @Actor() actor: DbActor,
    @Param('bucket') bucket: string,
    @UploadedFile() file: Express.Multer.File | undefined,
    @Body() body: { path?: string; upsert?: string | boolean },
  ) {
    if (!file) throw new BadRequestException('file is required');
    const upsert = body.upsert === true || body.upsert === 'true';
    return this.storage.upload(actor, bucket, body.path ?? '', { buffer: file.buffer, size: file.size, mimetype: file.mimetype || 'application/octet-stream' }, upsert);
  }

  @Get(':bucket/list')
  @ApiOperation({ summary: 'List files under a prefix (only files you can read)' })
  @ApiQuery({ name: 'prefix', required: false })
  @ApiQuery({ name: 'search', required: false })
  @ApiQuery({ name: 'limit', required: false })
  @ApiQuery({ name: 'offset', required: false })
  list(
    @Actor() actor: DbActor,
    @Param('bucket') bucket: string,
    @Query('prefix') prefix?: string,
    @Query('search') search?: string,
    @Query('limit') limit = '100',
    @Query('offset') offset = '0',
  ) {
    return this.storage.list(actor, bucket, prefix, Number(limit) || 100, Number(offset) || 0, search);
  }

  @Post(':bucket/sign')
  @HttpCode(200)
  @ApiOperation({ summary: 'Create a time-limited download URL', description: 'Send `path` for one URL or `paths` for several.' })
  @ApiBody({
    schema: {
      type: 'object',
      properties: {
        path: { type: 'string', example: '{tenant_id}/logo.png' },
        paths: { type: 'array', items: { type: 'string' } },
        expiresIn: { type: 'integer', example: 3600, description: 'Seconds (10 s – 7 days)' },
        download: { type: 'boolean', description: 'Ask the browser to save instead of display' },
      },
    },
  })
  sign(@Actor() actor: DbActor, @Param('bucket') bucket: string, @Body() body: { path?: string; paths?: string[]; expiresIn?: number; download?: boolean }) {
    if (Array.isArray(body.paths)) {
      return Promise.all(body.paths.map((p) => this.storage.createSignedUrl(actor, bucket, p, body.expiresIn, body.download)));
    }
    return this.storage.createSignedUrl(actor, bucket, body.path ?? '', body.expiresIn, body.download);
  }

  @Post(':bucket/move')
  @HttpCode(200)
  @ApiOperation({ summary: 'Rename / move a file' })
  @ApiBody({ schema: { type: 'object', required: ['from', 'to'], properties: { from: { type: 'string' }, to: { type: 'string' } } } })
  move(@Actor() actor: DbActor, @Param('bucket') bucket: string, @Body() body: { from?: string; to?: string }) {
    return this.storage.move(actor, bucket, body.from ?? '', body.to ?? '');
  }

  @Delete(':bucket')
  @ApiOperation({ summary: 'Delete files', description: 'Returns the files actually deleted (only those you may delete).' })
  @ApiBody({ schema: { type: 'object', required: ['paths'], properties: { paths: { type: 'array', items: { type: 'string' }, example: ['{tenant_id}/old.pdf'] } } } })
  remove(@Actor() actor: DbActor, @Param('bucket') bucket: string, @Body() body: { paths?: unknown }) {
    return this.storage.remove(actor, bucket, body.paths);
  }

  @Get(':bucket/object/*path')
  @PathParam()
  @ApiOperation({ summary: 'Download a file you can read' })
  async download(
    @Actor() actor: DbActor,
    @Param('bucket') bucket: string,
    @Param('path') path: Wildcard,
    @Query('download') download: string | undefined,
    @Res({ passthrough: true }) res: Response,
  ) {
    return this.send(res, await this.storage.download(actor, bucket, this.storage.cleanPath(path)), !!download);
  }

  @Public()
  @Get(':bucket/signed/*path')
  @PathParam()
  @ApiOperation({ summary: 'Download through a signed URL (no sign-in needed)' })
  async signed(
    @Param('bucket') bucket: string,
    @Param('path') path: Wildcard,
    @Query('token') token: string | undefined,
    @Query('download') download: string | undefined,
    @Res({ passthrough: true }) res: Response,
  ) {
    return this.send(res, await this.storage.downloadSigned(bucket, this.storage.cleanPath(path), token), !!download);
  }

  @Public()
  @Get(':bucket/public/*path')
  @PathParam()
  @ApiOperation({ summary: 'Download from a public bucket' })
  async publicFile(@Param('bucket') bucket: string, @Param('path') path: Wildcard, @Res({ passthrough: true }) res: Response) {
    return this.send(res, await this.storage.downloadPublic(bucket, this.storage.cleanPath(path)), false);
  }
}
