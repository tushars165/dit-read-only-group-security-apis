import { BadRequestException, ConflictException, ForbiddenException, Injectable, NotFoundException } from '@nestjs/common';
import { AuthUser, asUser } from '../common/auth-user';
import { AuthService } from '../auth/auth.service';
import { DatabaseService } from '../database/database.service';

const DEFAULT_ROLE = 'security_officer';

interface EmployeeRow {
  id: string;
  tenant_id: string;
  full_name: string | null;
  email: string | null;
  user_id: string | null;
  role_key: string | null;
  employment_status: string | null;
}

@Injectable()
export class AdminService {
  constructor(
    private readonly db: DatabaseService,
    private readonly auth: AuthService,
  ) {}

  /**
   * Creates a login for an employee with a temporary password, links it to the
   * employee record and grants the role (default: security officer). The user
   * must choose a new password at first sign-in. Everything happens in one
   * transaction, so a failure leaves nothing behind.
   *
   * (Port of the `create-employee-login` Supabase Edge Function.)
   */
  async createEmployeeLogin(caller: AuthUser, input: { employee_id: string; password: string; role_key?: string }) {
    // Checks run as the caller, so RLS keeps them to the caller's company.
    const { employee, roleKey } = await this.db.as(asUser(caller), async (db) => {
      const can = await db.query(`select public.has_permission('admin.users') as ok`);
      if (can.rows[0]?.ok !== true) throw new ForbiddenException('Permission "admin.users" is required to create logins');

      const found = await db.query<EmployeeRow>(
        `select id, tenant_id, full_name, email, user_id, role_key, employment_status from public.employees where id = $1`,
        [input.employee_id],
      );
      const employee = found.rows[0];
      if (!employee) throw new NotFoundException('Employee not found');
      if (employee.user_id) throw new ConflictException('This employee already has a login');
      if (['terminated', 'archived'].includes(employee.employment_status ?? '')) {
        throw new ConflictException("Can't create a login for a terminated or archived employee");
      }
      if (!(employee.email ?? '').trim()) throw new BadRequestException("Add the employee's email first; it's their sign-in");

      const roleKey = input.role_key || employee.role_key || DEFAULT_ROLE;
      const grant = await db.query(`select public.can_grant_role($1) as ok`, [roleKey]);
      if (grant.rows[0]?.ok !== true) throw new ForbiddenException(`You can't assign the role "${roleKey}"`);
      return { employee, roleKey };
    });

    const email = employee.email!.trim().toLowerCase();
    return this.db.transaction(async (db) => {
      const user = await this.auth
        .createConfirmedUser(db, {
          email,
          password: input.password,
          userMetadata: { full_name: employee.full_name, must_change_password: true },
          appMetadata: { tenant_id: employee.tenant_id },
        })
        .catch((err) => {
          if (err instanceof ConflictException) {
            throw new ConflictException('A login with this email already exists. Pick it under Login account on the employee form instead.');
          }
          throw err;
        });

      // Link and grant with service privileges (employees_apply_role grants the role).
      await db.query(`select set_config('role', 'service_role', true), set_config('request.jwt.claims', '{"role":"service_role"}', true)`);
      const linked = await db.query(
        `update public.employees set user_id = $1, role_key = $2
          where id = $3 and (user_id is null or user_id = $1) returning id`,
        [user.id, roleKey, employee.id],
      );
      if (linked.rowCount !== 1) throw new ConflictException("Couldn't link the login to the employee; nothing was created");

      if (roleKey === DEFAULT_ROLE) {
        // Patrol screens find the officer through security_officers.
        await db.query(
          `insert into public.security_officers (tenant_id, employee_id, status)
           select $1, $2, 'active'
            where not exists (select 1 from public.security_officers
                               where tenant_id = $1 and employee_id = $2 and deleted_at is null)`,
          [employee.tenant_id, employee.id],
        );
      }
      return { user_id: user.id, email, role_key: roleKey };
    });
  }

  /** Suspends or re-enables a login of the caller's company. */
  async setLoginSuspended(caller: AuthUser, userId: string, suspended: boolean) {
    await this.db.as(asUser(caller), async (db) => {
      const can = await db.query(`select public.has_permission('admin.users') as ok`);
      if (can.rows[0]?.ok !== true) throw new ForbiddenException('Permission "admin.users" is required');
      const same = await db.query(
        `select 1 from public.profiles p where p.id = $1 and p.tenant_id = public.current_tenant_id()`,
        [userId],
      );
      if (!same.rowCount) throw new NotFoundException('User not found in your company');
      if (userId === caller.id) throw new BadRequestException("You can't suspend your own login");
    });
    await this.db.transaction(async (db) => {
      await db.query(`update auth.users set banned_until = case when $2 then 'infinity'::timestamptz end, updated_at = now() where id = $1`, [
        userId,
        suspended,
      ]);
      if (suspended) await db.query('update auth.refresh_tokens set revoked_at = now() where user_id = $1 and revoked_at is null', [userId]);
    });
    return { user_id: userId, suspended };
  }
}
