import { createParamDecorator, ExecutionContext, UnauthorizedException } from '@nestjs/common';
import { ANON, AuthUser, DbActor, SERVICE, asUser } from '../auth-user';

export interface AuthedRequest {
  user?: AuthUser;
  isService?: boolean;
}

/** The database actor for this request (user, service or anon). */
export const Actor = createParamDecorator((_: unknown, ctx: ExecutionContext): DbActor => {
  const req = ctx.switchToHttp().getRequest<AuthedRequest>();
  if (req.isService) return SERVICE;
  return req.user ? asUser(req.user) : ANON;
});

/** The signed-in user; 401 when there is none. */
export const CurrentUser = createParamDecorator((_: unknown, ctx: ExecutionContext): AuthUser => {
  const req = ctx.switchToHttp().getRequest<AuthedRequest>();
  if (!req.user) throw new UnauthorizedException('Sign in first');
  return req.user;
});

/** The raw query string object (generic endpoints validate it against the schema themselves). */
export const RawQuery = createParamDecorator((_: unknown, ctx: ExecutionContext): Record<string, unknown> => {
  return { ...(ctx.switchToHttp().getRequest<{ query: Record<string, unknown> }>().query ?? {}) };
});

/** The raw JSON body (object or array). */
export const RawBody = createParamDecorator((_: unknown, ctx: ExecutionContext): unknown => {
  return ctx.switchToHttp().getRequest<{ body: unknown }>().body;
});
