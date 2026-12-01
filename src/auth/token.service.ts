import { Injectable, UnauthorizedException } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { JwtService } from '@nestjs/jwt';
import { createHash, randomBytes, randomUUID } from 'node:crypto';
import { AppConfig } from '../config/configuration';
import { AuthUser } from '../common/auth-user';
import { Db } from '../database/database.service';

export interface UserRow {
  id: string;
  email: string | null;
  encrypted_password: string | null;
  email_confirmed_at: string | null;
  last_sign_in_at: string | null;
  banned_until: string | null;
  deleted_at: string | null;
  raw_app_meta_data: Record<string, unknown>;
  raw_user_meta_data: Record<string, unknown>;
  created_at: string;
  updated_at: string;
}

export interface Session {
  access_token: string;
  token_type: 'bearer';
  expires_in: number;
  expires_at: number;
  refresh_token: string;
  user: PublicUser;
}

export interface PublicUser {
  id: string;
  email: string | null;
  email_confirmed_at: string | null;
  last_sign_in_at: string | null;
  app_metadata: Record<string, unknown>;
  user_metadata: Record<string, unknown>;
  created_at: string;
  updated_at: string;
}

interface AccessClaims {
  sub: string;
  email: string | null;
  role: 'authenticated';
  aud: 'authenticated';
  session_id: string;
  app_metadata: Record<string, unknown>;
  user_metadata: Record<string, unknown>;
}

export const sha256 = (value: string) => createHash('sha256').update(value).digest('hex');
export const randomToken = () => randomBytes(32).toString('base64url');

export function toPublicUser(u: UserRow): PublicUser {
  return {
    id: u.id,
    email: u.email,
    email_confirmed_at: u.email_confirmed_at,
    last_sign_in_at: u.last_sign_in_at,
    app_metadata: u.raw_app_meta_data ?? {},
    user_metadata: u.raw_user_meta_data ?? {},
    created_at: u.created_at,
    updated_at: u.updated_at,
  };
}

/**
 * Access tokens: short-lived HS256 JWTs with Supabase-shaped claims.
 * Refresh tokens: opaque random strings, stored hashed, rotated on every use;
 * reusing a rotated token revokes its whole session family (theft detection).
 */
@Injectable()
export class TokenService {
  private readonly ttl: number;
  private readonly refreshDays: number;
  private readonly issuer: string;

  constructor(
    private readonly jwt: JwtService,
    config: ConfigService<AppConfig, true>,
  ) {
    const auth = config.get('auth', { infer: true });
    this.ttl = auth.accessTtlSeconds;
    this.refreshDays = auth.refreshTtlDays;
    this.issuer = auth.jwtIssuer;
  }

  verifyAccessToken(token: string): AuthUser {
    let claims: AccessClaims;
    try {
      claims = this.jwt.verify<AccessClaims>(token, { issuer: this.issuer, audience: 'authenticated', algorithms: ['HS256'] });
    } catch {
      throw new UnauthorizedException('Invalid or expired access token');
    }
    if (!claims.sub || claims.role !== 'authenticated') throw new UnauthorizedException('Invalid access token');
    return {
      id: claims.sub,
      email: claims.email ?? null,
      role: 'authenticated',
      sessionId: claims.session_id,
      appMetadata: claims.app_metadata ?? {},
      userMetadata: claims.user_metadata ?? {},
    };
  }

  /** Short-lived signed token for links (e.g. realtime stream via EventSource). */
  signAccess(user: UserRow, sessionId: string) {
    const claims: AccessClaims = {
      sub: user.id,
      email: user.email,
      role: 'authenticated',
      aud: 'authenticated',
      session_id: sessionId,
      app_metadata: user.raw_app_meta_data ?? {},
      user_metadata: user.raw_user_meta_data ?? {},
    };
    return this.jwt.sign(claims, { expiresIn: this.ttl, issuer: this.issuer, algorithm: 'HS256' });
  }

  /** Issues a new session (new refresh-token family) inside the caller's transaction. */
  async issueSession(db: Db, user: UserRow, meta: { userAgent?: string; ip?: string }, familyId: string = randomUUID(), parentId?: string): Promise<Session> {
    const refresh = randomToken();
    await db.query(
      `insert into auth.refresh_tokens (user_id, family_id, token_hash, parent_id, expires_at, user_agent, ip)
       values ($1, $2, $3, $4, now() + make_interval(days => $5), $6, $7)`,
      [user.id, familyId, sha256(refresh), parentId ?? null, this.refreshDays, meta.userAgent?.slice(0, 300) ?? null, meta.ip ?? null],
    );
    const now = Math.floor(Date.now() / 1000);
    return {
      access_token: this.signAccess(user, familyId),
      token_type: 'bearer',
      expires_in: this.ttl,
      expires_at: now + this.ttl,
      refresh_token: refresh,
      user: toPublicUser(user),
    };
  }
}
