import {
  BadRequestException,
  ConflictException,
  ForbiddenException,
  Injectable,
  Logger,
  UnauthorizedException,
} from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import * as bcrypt from 'bcryptjs';
import { AppConfig } from '../config/configuration';
import { AuthUser, asUser } from '../common/auth-user';
import { Db, DatabaseService } from '../database/database.service';
import { MailService } from '../mail/mail.service';
import { randomToken, Session, sha256, toPublicUser, TokenService, UserRow } from './token.service';

const USER_COLUMNS = `id, email, encrypted_password, email_confirmed_at, last_sign_in_at, banned_until, deleted_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at`;

// Compared against when the email is unknown, so timing doesn't reveal which emails exist.
const DUMMY_HASH = bcrypt.hashSync('not-a-real-password', 10);

export interface RequestMeta {
  userAgent?: string;
  ip?: string;
}

@Injectable()
export class AuthService {
  private readonly logger = new Logger(AuthService.name);
  private readonly cfg: AppConfig['auth'];
  private readonly appUrl: string;

  constructor(
    private readonly db: DatabaseService,
    private readonly tokens: TokenService,
    private readonly mail: MailService,
    config: ConfigService<AppConfig, true>,
  ) {
    this.cfg = config.get('auth', { infer: true });
    this.appUrl = config.get('appUrl', { infer: true });
  }

  private hash(password: string) {
    return bcrypt.hash(password, this.cfg.bcryptRounds);
  }

  private checkPassword(password: string) {
    if (password.length < this.cfg.minPasswordLength) {
      throw new BadRequestException(`Password must be at least ${this.cfg.minPasswordLength} characters`);
    }
  }

  private async findByEmail(db: Db, email: string): Promise<UserRow | undefined> {
    const { rows } = await db.query<UserRow>(
      `select ${USER_COLUMNS} from auth.users where lower(email) = lower($1) and deleted_at is null`,
      [email.trim()],
    );
    return rows[0];
  }

  async findById(id: string): Promise<UserRow | undefined> {
    const rows = await this.db.query<UserRow>(`select ${USER_COLUMNS} from auth.users where id = $1 and deleted_at is null`, [id]);
    return rows[0];
  }

  private assertActive(user: UserRow) {
    if (user.banned_until && new Date(user.banned_until) > new Date()) throw new ForbiddenException('This account is suspended');
  }

  /**
   * Creates a login. The database trigger on auth.users provisions the rest
   * (workspace or join-existing-company, profile, roles, employee record),
   * using `full_name` / `company_name` from user metadata.
   */
  async signUp(input: { email: string; password: string; full_name?: string; company_name?: string; data?: Record<string, unknown> }, meta: RequestMeta) {
    this.checkPassword(input.password);
    const metadata = { ...(input.data ?? {}) } as Record<string, unknown>;
    if (input.full_name) metadata.full_name = input.full_name;
    if (input.company_name) metadata.company_name = input.company_name;
    delete metadata.must_change_password;
    const hash = await this.hash(input.password);
    const confirmNow = !this.cfg.requireEmailConfirmation;

    return this.db.transaction(async (db) => {
      if (await this.findByEmail(db, input.email)) throw new ConflictException('A user with this email already exists');
      const { rows } = await db.query<UserRow>(
        `insert into auth.users (email, encrypted_password, email_confirmed_at, raw_user_meta_data, raw_app_meta_data)
         values (lower($1), $2, case when $3 then now() end, $4::jsonb, '{"provider":"email","providers":["email"]}'::jsonb)
         returning ${USER_COLUMNS}`,
        [input.email.trim(), hash, confirmNow, JSON.stringify(metadata)],
      );
      const user = rows[0];
      if (!confirmNow) {
        await this.sendToken(db, user, 'confirmation');
        return { user: toPublicUser(user), session: null, confirmation_required: true };
      }
      await db.query('update auth.users set last_sign_in_at = now() where id = $1', [user.id]);
      const session = await this.tokens.issueSession(db, user, meta);
      return { user: session.user, session, confirmation_required: false };
    });
  }

  async signIn(email: string, password: string, meta: RequestMeta): Promise<Session> {
    return this.db.transaction(async (db) => {
      const user = await this.findByEmail(db, email);
      const ok = await bcrypt.compare(password, user?.encrypted_password ?? DUMMY_HASH);
      if (!user || !user.encrypted_password || !ok) throw new UnauthorizedException('Invalid email or password');
      if (!user.email_confirmed_at) throw new ForbiddenException('Confirm your email address before signing in');
      this.assertActive(user);
      const { rows } = await db.query<UserRow>(
        `update auth.users set last_sign_in_at = now() where id = $1 returning ${USER_COLUMNS}`,
        [user.id],
      );
      return this.tokens.issueSession(db, rows[0], meta);
    });
  }

  async refresh(refreshToken: string, meta: RequestMeta): Promise<Session> {
    const result = await this.db.transaction(async (db): Promise<Session | 'reused'> => {
      const { rows } = await db.query<{ id: string; user_id: string; family_id: string; revoked_at: string | null; expires_at: string }>(
        `select id, user_id, family_id, revoked_at, expires_at from auth.refresh_tokens where token_hash = $1 for update`,
        [sha256(refreshToken)],
      );
      const token = rows[0];
      if (!token) throw new UnauthorizedException('Invalid refresh token');
      if (token.revoked_at) {
        // A rotated token was presented again: assume it was stolen, end the session.
        // (returned, not thrown, so the revocation commits)
        await db.query('update auth.refresh_tokens set revoked_at = now() where family_id = $1 and revoked_at is null', [token.family_id]);
        this.logger.warn(`refresh token reuse detected for user ${token.user_id}; session revoked`);
        return 'reused';
      }
      if (new Date(token.expires_at) < new Date()) throw new UnauthorizedException('Session expired, sign in again');
      const user = (await db.query<UserRow>(`select ${USER_COLUMNS} from auth.users where id = $1 and deleted_at is null`, [token.user_id])).rows[0];
      if (!user) throw new UnauthorizedException('Session expired, sign in again');
      this.assertActive(user);
      await db.query('update auth.refresh_tokens set revoked_at = now() where id = $1', [token.id]);
      return this.tokens.issueSession(db, user, meta, token.family_id, token.id);
    });
    if (result === 'reused') throw new UnauthorizedException('Session expired, sign in again');
    return result;
  }

  async signOut(user: AuthUser, refreshToken: string | undefined, scope: 'local' | 'global' = 'local') {
    if (scope === 'global') {
      await this.db.query('update auth.refresh_tokens set revoked_at = now() where user_id = $1 and revoked_at is null', [user.id]);
      return { signed_out: 'global' };
    }
    if (refreshToken) {
      await this.db.query(
        `update auth.refresh_tokens set revoked_at = now()
          where family_id = (select family_id from auth.refresh_tokens where token_hash = $1 and user_id = $2)
            and revoked_at is null`,
        [sha256(refreshToken), user.id],
      );
    } else if (user.sessionId) {
      await this.db.query('update auth.refresh_tokens set revoked_at = now() where family_id = $1 and user_id = $2 and revoked_at is null', [
        user.sessionId,
        user.id,
      ]);
    }
    return { signed_out: 'local' };
  }

  /** The signed-in user with profile, effective permissions and companies. */
  async me(user: AuthUser) {
    const row = await this.findById(user.id);
    if (!row) throw new UnauthorizedException('Account no longer exists');
    const extras = await this.db.as(asUser(user), async (db) => {
      const profile = (await db.query('select * from public.profiles where id = auth.uid()')).rows[0] ?? null;
      const permissions = (await db.query('select * from public.my_permissions()')).rows.map((r) => Object.values(r)[0]);
      const companies = await db
        .query('select * from public.my_companies()')
        .then((r) => r.rows)
        .catch(() => []);
      return { profile, permissions, companies };
    });
    return { user: toPublicUser(row), ...extras };
  }

  async updateMetadata(user: AuthUser, data: Record<string, unknown> = {}) {
    const patch = { ...data };
    delete patch.must_change_password; // only cleared by changing the password
    const rows = await this.db.query<UserRow>(
      `update auth.users set raw_user_meta_data = raw_user_meta_data || $2::jsonb, updated_at = now()
        where id = $1 and deleted_at is null returning ${USER_COLUMNS}`,
      [user.id, JSON.stringify(patch)],
    );
    if (!rows[0]) throw new UnauthorizedException('Account no longer exists');
    return toPublicUser(rows[0]);
  }

  /**
   * Changes the password. Accounts created with a temporary password
   * (user_metadata.must_change_password) may do so without the current one.
   * Every other session of the user is signed out.
   */
  async changePassword(user: AuthUser, current: string | undefined, next: string, meta: RequestMeta): Promise<Session> {
    this.checkPassword(next);
    return this.db.transaction(async (db) => {
      const row = (await db.query<UserRow>(`select ${USER_COLUMNS} from auth.users where id = $1 and deleted_at is null for update`, [user.id])).rows[0];
      if (!row) throw new UnauthorizedException('Account no longer exists');
      const mustChange = row.raw_user_meta_data?.must_change_password === true;
      if (!mustChange) {
        if (!current || !(await bcrypt.compare(current, row.encrypted_password ?? DUMMY_HASH))) {
          throw new BadRequestException('Current password is incorrect');
        }
      }
      if (row.encrypted_password && (await bcrypt.compare(next, row.encrypted_password))) {
        throw new BadRequestException('Choose a password different from the current one');
      }
      const updated = (
        await db.query<UserRow>(
          `update auth.users set encrypted_password = $2, raw_user_meta_data = raw_user_meta_data - 'must_change_password', updated_at = now()
            where id = $1 returning ${USER_COLUMNS}`,
          [user.id, await this.hash(next)],
        )
      ).rows[0];
      await db.query('update auth.refresh_tokens set revoked_at = now() where user_id = $1 and revoked_at is null', [user.id]);
      return this.tokens.issueSession(db, updated, meta);
    });
  }

  private async sendToken(db: Db, user: UserRow, type: 'confirmation' | 'recovery') {
    const token = randomToken();
    await db.query(`update auth.one_time_tokens set used_at = now() where user_id = $1 and token_type = $2 and used_at is null`, [user.id, type]);
    await db.query(
      `insert into auth.one_time_tokens (user_id, token_type, token_hash, expires_at)
       values ($1, $2, $3, now() + case when $2 = 'recovery' then interval '1 hour' else interval '24 hours' end)`,
      [user.id, type, sha256(token)],
    );
    await db.query(`update auth.users set ${type === 'recovery' ? 'recovery_sent_at' : 'confirmation_sent_at'} = now() where id = $1`, [user.id]);
    const link =
      type === 'recovery'
        ? `${this.appUrl}/login?mode=reset&token=${encodeURIComponent(token)}`
        : `${this.appUrl}/login?mode=confirm&token=${encodeURIComponent(token)}`;
    const subject = type === 'recovery' ? 'Reset your password' : 'Confirm your email address';
    const text =
      type === 'recovery'
        ? `Someone asked to reset the password for this account.\n\nOpen this link within an hour to choose a new one:\n${link}\n\nIf it wasn't you, ignore this email.`
        : `Welcome! Confirm your email address to finish signing up:\n${link}\n\nThe link is valid for 24 hours.`;
    if (user.email) await this.mail.send(user.email, subject, text);
  }

  private async consumeToken(db: Db, token: string, type: 'confirmation' | 'recovery') {
    const { rows } = await db.query<{ user_id: string }>(
      `update auth.one_time_tokens set used_at = now()
        where token_hash = $1 and token_type = $2 and used_at is null and expires_at > now()
        returning user_id`,
      [sha256(token), type],
    );
    if (!rows[0]) throw new BadRequestException('This link is invalid or has expired');
    return rows[0].user_id;
  }

  /** Always succeeds, so the endpoint can't be used to find out which emails have accounts. */
  async forgotPassword(email: string) {
    await this.db.transaction(async (db) => {
      const user = await this.findByEmail(db, email);
      if (user && !(user.banned_until && new Date(user.banned_until) > new Date())) await this.sendToken(db, user, 'recovery');
    });
    return { sent: true };
  }

  async resetPassword(token: string, password: string, meta: RequestMeta): Promise<Session> {
    this.checkPassword(password);
    const hash = await this.hash(password);
    return this.db.transaction(async (db) => {
      const userId = await this.consumeToken(db, token, 'recovery');
      const user = (
        await db.query<UserRow>(
          `update auth.users
              set encrypted_password = $2, raw_user_meta_data = raw_user_meta_data - 'must_change_password',
                  email_confirmed_at = coalesce(email_confirmed_at, now()), updated_at = now()
            where id = $1 and deleted_at is null returning ${USER_COLUMNS}`,
          [userId, hash],
        )
      ).rows[0];
      if (!user) throw new BadRequestException('This link is invalid or has expired');
      this.assertActive(user);
      await db.query('update auth.refresh_tokens set revoked_at = now() where user_id = $1 and revoked_at is null', [userId]);
      return this.tokens.issueSession(db, user, meta);
    });
  }

  async verifyEmail(token: string, meta: RequestMeta): Promise<Session> {
    return this.db.transaction(async (db) => {
      const userId = await this.consumeToken(db, token, 'confirmation');
      // Confirming fires the provisioning triggers that wait for a confirmed email.
      const user = (
        await db.query<UserRow>(
          `update auth.users set email_confirmed_at = coalesce(email_confirmed_at, now()), last_sign_in_at = now(), updated_at = now()
            where id = $1 and deleted_at is null returning ${USER_COLUMNS}`,
          [userId],
        )
      ).rows[0];
      if (!user) throw new BadRequestException('This link is invalid or has expired');
      return this.tokens.issueSession(db, user, meta);
    });
  }

  async resendConfirmation(email: string) {
    await this.db.transaction(async (db) => {
      const user = await this.findByEmail(db, email);
      if (user && !user.email_confirmed_at) await this.sendToken(db, user, 'confirmation');
    });
    return { sent: true };
  }

  /** Active sessions (refresh-token families) of the user. */
  async sessions(user: AuthUser) {
    return this.db.query(
      `select distinct on (family_id) family_id as id, user_agent, ip, created_at as last_refreshed_at, expires_at,
              family_id = $2 as current
         from auth.refresh_tokens
        where user_id = $1 and revoked_at is null and expires_at > now()
        order by family_id, created_at desc`,
      [user.id, user.sessionId ?? null],
    );
  }

  async revokeSession(user: AuthUser, sessionId: string) {
    await this.db.query('update auth.refresh_tokens set revoked_at = now() where user_id = $1 and family_id = $2 and revoked_at is null', [
      user.id,
      sessionId,
    ]);
    return { revoked: true };
  }

  /** Used by admin flows: creates a confirmed login inside an existing transaction. */
  async createConfirmedUser(db: Db, input: { email: string; password: string; userMetadata: Record<string, unknown>; appMetadata: Record<string, unknown> }) {
    this.checkPassword(input.password);
    if (await this.findByEmail(db, input.email)) throw new ConflictException('A login with this email already exists');
    const { rows } = await db.query<UserRow>(
      `insert into auth.users (email, encrypted_password, email_confirmed_at, raw_user_meta_data, raw_app_meta_data)
       values (lower($1), $2, now(), $3::jsonb, $4::jsonb) returning ${USER_COLUMNS}`,
      [
        input.email.trim(),
        await this.hash(input.password),
        JSON.stringify(input.userMetadata),
        JSON.stringify({ provider: 'email', providers: ['email'], ...input.appMetadata }),
      ],
    );
    return rows[0];
  }
}
