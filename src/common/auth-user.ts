/** The caller of a request, as resolved by the auth guard. */
export interface AuthUser {
  id: string;
  email: string | null;
  role: 'authenticated';
  sessionId?: string;
  appMetadata: Record<string, unknown>;
  userMetadata: Record<string, unknown>;
}

/**
 * Who a database transaction runs as:
 * - `user`: role `authenticated` with the user's JWT claims (RLS applies)
 * - `anon`: role `anon`, no claims (RLS applies)
 * - `service`: role `service_role` (bypasses RLS; server-to-server only)
 */
export type DbActor =
  | { kind: 'user'; user: AuthUser }
  | { kind: 'anon' }
  | { kind: 'service' };

export const asUser = (user: AuthUser): DbActor => ({ kind: 'user', user });
export const ANON: DbActor = { kind: 'anon' };
export const SERVICE: DbActor = { kind: 'service' };

/** JWT claims as Supabase/PostgREST shape them (read by auth.uid(), auth.jwt()). */
export function claimsFor(user: AuthUser) {
  return {
    sub: user.id,
    email: user.email,
    role: 'authenticated',
    aud: 'authenticated',
    session_id: user.sessionId,
    app_metadata: user.appMetadata,
    user_metadata: user.userMetadata,
  };
}
