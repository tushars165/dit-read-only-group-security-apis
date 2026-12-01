import { BadRequestException, ForbiddenException, Injectable, NotFoundException, PayloadTooLargeException } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { createHmac, randomUUID, timingSafeEqual } from 'node:crypto';
import { createReadStream, existsSync } from 'node:fs';
import { mkdir, rename, rm, stat, writeFile } from 'node:fs/promises';
import { dirname, join, resolve, sep } from 'node:path';
import { AppConfig } from '../config/configuration';
import { DbActor, SERVICE } from '../common/auth-user';
import { DatabaseService } from '../database/database.service';

export interface Bucket {
  id: string;
  public: boolean;
  file_size_limit: number | null;
  allowed_mime_types: string[] | null;
}

export interface StoredObject {
  id: string;
  bucket_id: string;
  name: string;
  owner: string | null;
  metadata: { size?: number; mimetype?: string } | null;
  created_at: string;
  updated_at: string;
}

/**
 * File storage with the same access rules as before: object rows live in
 * storage.objects and every read/write goes through the RLS policies the
 * migrations define for each bucket (e.g. `{tenant_id}/...` folders). Bytes
 * are kept on local disk under STORAGE_DIR/{bucket}/{path}.
 */
@Injectable()
export class StorageService {
  private readonly root: string;
  private readonly secret: string;
  private readonly maxBytes: number;
  private readonly publicUrl: string;
  private readonly prefix: string;

  constructor(
    private readonly db: DatabaseService,
    config: ConfigService<AppConfig, true>,
  ) {
    const s = config.get('storage', { infer: true });
    this.root = s.dir;
    this.secret = s.signingSecret;
    this.maxBytes = s.maxUploadBytes;
    this.publicUrl = config.get('publicUrl', { infer: true });
    this.prefix = config.get('apiPrefix', { infer: true });
  }

  /** Validates an object path: relative, no traversal, no empty segments. */
  cleanPath(raw: string | string[] | undefined): string {
    const path = (Array.isArray(raw) ? raw.join('/') : (raw ?? '')).replace(/^\/+/, '');
    if (!path || path.length > 1024) throw new BadRequestException('Object path is required');
    const parts = path.split('/');
    if (parts.some((p) => !p || p === '.' || p === '..' || /[\0\\]/.test(p))) throw new BadRequestException('Invalid object path');
    return path;
  }

  private diskPath(bucket: string, path: string) {
    const base = resolve(this.root, bucket);
    const full = resolve(base, path);
    if (!full.startsWith(base + sep)) throw new BadRequestException('Invalid object path');
    return full;
  }

  async bucket(id: string): Promise<Bucket> {
    const rows = await this.db.query<Bucket>('select id, public, file_size_limit, allowed_mime_types from storage.buckets where id = $1', [id]);
    if (!rows[0]) throw new NotFoundException(`Bucket "${id}" not found`);
    return rows[0];
  }

  async listBuckets() {
    return this.db.query('select id, name, public, file_size_limit, allowed_mime_types from storage.buckets order by id');
  }

  private checkFile(bucket: Bucket, file: { size: number; mimetype: string }) {
    const limit = Math.min(bucket.file_size_limit ?? this.maxBytes, this.maxBytes);
    if (file.size > limit) throw new PayloadTooLargeException(`File is larger than ${Math.round(limit / 1024 / 1024)} MB`);
    const allowed = bucket.allowed_mime_types;
    if (allowed?.length) {
      const ok = allowed.some((pattern) =>
        pattern.endsWith('/*') ? file.mimetype.startsWith(pattern.slice(0, -1)) : pattern === file.mimetype,
      );
      if (!ok) throw new BadRequestException(`File type ${file.mimetype} is not allowed in this bucket`);
    }
  }

  async upload(actor: DbActor, bucketId: string, rawPath: string, file: { buffer: Buffer; size: number; mimetype: string }, upsert = false) {
    const path = this.cleanPath(rawPath);
    const bucket = await this.bucket(bucketId);
    this.checkFile(bucket, file);
    const target = this.diskPath(bucket.id, path);
    const temp = `${target}.${randomUUID()}.uploading`;
    await mkdir(dirname(target), { recursive: true });
    await writeFile(temp, file.buffer);
    try {
      const row = await this.db.as(actor, async (db) => {
        const metadata = JSON.stringify({ size: file.size, mimetype: file.mimetype, contentLength: file.size });
        const owner = actor.kind === 'user' ? actor.user.id : null;
        const sql = upsert
          ? `insert into storage.objects (bucket_id, name, owner, owner_id, metadata) values ($1, $2, $3::uuid, $3::text, $4::jsonb)
             on conflict (bucket_id, name) do update set metadata = excluded.metadata, updated_at = now(), owner = excluded.owner
             returning id, bucket_id, name, owner, metadata, created_at, updated_at`
          : `insert into storage.objects (bucket_id, name, owner, owner_id, metadata) values ($1, $2, $3::uuid, $3::text, $4::jsonb)
             returning id, bucket_id, name, owner, metadata, created_at, updated_at`;
        const { rows } = await db.query<StoredObject>(sql, [bucket.id, path, owner, metadata]);
        // Move the bytes into place before the row commits.
        await rename(temp, target);
        return rows[0];
      });
      return { ...row, path: row.name, fullPath: `${bucket.id}/${row.name}` };
    } catch (err) {
      await rm(temp, { force: true });
      const e = err as { code?: string };
      if (e.code === '23505') throw new BadRequestException('A file already exists at this path (pass upsert=true to replace it)');
      if (e.code === '42501') throw new ForbiddenException("You don't have permission to upload here");
      throw err;
    }
  }

  /** Reads the object row as the actor (RLS decides) and returns a stream. */
  async download(actor: DbActor, bucketId: string, rawPath: string) {
    const path = this.cleanPath(rawPath);
    const rows = await this.db.as(actor, (db) =>
      db.query<StoredObject>('select id, bucket_id, name, owner, metadata, created_at, updated_at from storage.objects where bucket_id = $1 and name = $2', [
        bucketId,
        path,
      ]),
    );
    const obj = rows.rows[0];
    if (!obj) throw new NotFoundException('File not found');
    return this.openStream(obj);
  }

  private async openStream(obj: StoredObject) {
    const file = this.diskPath(obj.bucket_id, obj.name);
    if (!existsSync(file)) throw new NotFoundException('File content is missing');
    const info = await stat(file);
    return {
      stream: createReadStream(file),
      size: info.size,
      mimetype: obj.metadata?.mimetype ?? 'application/octet-stream',
      filename: obj.name.split('/').pop()!,
    };
  }

  async downloadPublic(bucketId: string, rawPath: string) {
    const bucket = await this.bucket(bucketId);
    if (!bucket.public) throw new NotFoundException('File not found');
    return this.download(SERVICE, bucketId, rawPath);
  }

  async list(actor: DbActor, bucketId: string, prefix = '', limit = 100, offset = 0, search?: string) {
    const clean = prefix ? this.cleanPath(prefix.replace(/\/+$/, '')) + '/' : '';
    const { rows } = await this.db.as(actor, (db) =>
      db.query(
        `select id, name, owner, metadata, created_at, updated_at from storage.objects
          where bucket_id = $1 and name like $2 escape '\\' and ($5::text is null or name ilike $5)
          order by name limit $3 offset $4`,
        [bucketId, clean.replace(/[\\%_]/g, (m) => `\\${m}`) + '%', Math.min(limit, 1000), offset, search ? `%${search}%` : null],
      ),
    );
    return rows;
  }

  async remove(actor: DbActor, bucketId: string, rawPaths: unknown) {
    if (!Array.isArray(rawPaths) || !rawPaths.length) throw new BadRequestException('paths must be a non-empty array');
    const paths = rawPaths.map((p) => this.cleanPath(String(p)));
    const { rows } = await this.db.as(actor, (db) =>
      db.query<{ name: string }>('delete from storage.objects where bucket_id = $1 and name = any($2::text[]) returning name', [bucketId, paths]),
    );
    await Promise.all(rows.map((r) => rm(this.diskPath(bucketId, r.name), { force: true })));
    return rows.map((r) => ({ name: r.name }));
  }

  async move(actor: DbActor, bucketId: string, from: string, to: string) {
    const src = this.cleanPath(from);
    const dst = this.cleanPath(to);
    await this.db.as(actor, async (db) => {
      const { rowCount } = await db.query('update storage.objects set name = $3, updated_at = now() where bucket_id = $1 and name = $2', [bucketId, src, dst]);
      if (!rowCount) throw new NotFoundException('File not found');
      const target = this.diskPath(bucketId, dst);
      await mkdir(dirname(target), { recursive: true });
      await rename(this.diskPath(bucketId, src), target);
    });
    return { from: src, to: dst };
  }

  // ------------------------------------------------------------ signed URLs

  private sign(bucket: string, path: string, exp: number) {
    return createHmac('sha256', this.secret).update(`${bucket}\n${path}\n${exp}`).digest('base64url');
  }

  /** Creates a time-limited URL for an object the actor can read. */
  async createSignedUrl(actor: DbActor, bucketId: string, rawPath: string, expiresIn = 3600, download = false) {
    const path = this.cleanPath(rawPath);
    const ttl = Math.min(Math.max(Math.floor(expiresIn) || 3600, 10), 7 * 24 * 3600);
    const { rowCount } = await this.db.as(actor, (db) =>
      db.query('select 1 from storage.objects where bucket_id = $1 and name = $2', [bucketId, path]),
    );
    if (!rowCount) throw new NotFoundException('File not found');
    const exp = Math.floor(Date.now() / 1000) + ttl;
    const token = `${exp}.${this.sign(bucketId, path, exp)}`;
    const encoded = path.split('/').map(encodeURIComponent).join('/');
    const signedUrl = `${this.publicUrl}/${this.prefix}/storage/${encodeURIComponent(bucketId)}/signed/${encoded}?token=${token}${download ? '&download=1' : ''}`;
    return { path, signedUrl, expiresAt: new Date(exp * 1000).toISOString() };
  }

  async downloadSigned(bucketId: string, rawPath: string, token: string | undefined) {
    const path = this.cleanPath(rawPath);
    const [expRaw, sig] = (token ?? '').split('.');
    const exp = Number(expRaw);
    if (!sig || !Number.isFinite(exp) || exp < Date.now() / 1000) throw new ForbiddenException('This link has expired');
    const expected = Buffer.from(this.sign(bucketId, path, exp));
    const given = Buffer.from(sig);
    if (expected.length !== given.length || !timingSafeEqual(expected, given)) throw new ForbiddenException('Invalid link');
    return this.download(SERVICE, bucketId, path);
  }

  publicUrlFor(bucketId: string, path: string) {
    return `${this.publicUrl}/${this.prefix}/storage/${encodeURIComponent(bucketId)}/public/${path.split('/').map(encodeURIComponent).join('/')}`;
  }

  /** Housekeeping: object rows whose files are gone and files without rows are reported (not deleted). */
  async verify() {
    const rows = await this.db.query<{ bucket_id: string; name: string }>('select bucket_id, name from storage.objects');
    const missing = rows.filter((r) => !existsSync(join(this.root, r.bucket_id, r.name)));
    return { objects: rows.length, missing: missing.map((m) => `${m.bucket_id}/${m.name}`) };
  }
}
