import { CanActivate, ExecutionContext, Injectable, UnauthorizedException } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { Reflector } from '@nestjs/core';
import { timingSafeEqual } from 'node:crypto';
import { AppConfig } from '../../config/configuration';
import { TokenService } from '../../auth/token.service';
import { IS_PUBLIC, OPTIONAL_AUTH } from '../decorators/public.decorator';
import { AuthedRequest } from '../decorators/actor.decorator';

/**
 * Global guard. Resolves the caller from either
 *  - `Authorization: Bearer <access token>` (a user), or
 *  - `X-Service-Key: <SERVICE_API_KEY>` (trusted server-to-server, role service_role).
 * Routes are private unless marked @Public() or @OptionalAuth().
 */
@Injectable()
export class AuthGuard implements CanActivate {
  private readonly serviceKey: Buffer | null;

  constructor(
    private readonly reflector: Reflector,
    private readonly tokens: TokenService,
    config: ConfigService<AppConfig, true>,
  ) {
    const key = config.get('serviceApiKey', { infer: true });
    this.serviceKey = key && key.length >= 32 ? Buffer.from(key) : null;
  }

  canActivate(context: ExecutionContext): boolean {
    if (context.getType() !== 'http') return true;
    const req = context.switchToHttp().getRequest<AuthedRequest & { headers: Record<string, string | undefined>; query: Record<string, unknown> }>();
    const flags = [context.getHandler(), context.getClass()];
    const isPublic = this.reflector.getAllAndOverride<boolean>(IS_PUBLIC, flags);
    const optional = this.reflector.getAllAndOverride<boolean>(OPTIONAL_AUTH, flags);

    const serviceHeader = req.headers['x-service-key'];
    if (serviceHeader && this.serviceKey) {
      const given = Buffer.from(serviceHeader);
      if (given.length === this.serviceKey.length && timingSafeEqual(given, this.serviceKey)) {
        req.isService = true;
        return true;
      }
      throw new UnauthorizedException('Invalid service key');
    }

    const header = req.headers.authorization ?? '';
    const token = header.startsWith('Bearer ') ? header.slice(7).trim() : undefined;
    if (token) {
      req.user = this.tokens.verifyAccessToken(token); // throws 401 when invalid/expired
      return true;
    }
    if (isPublic || optional) return true;
    throw new UnauthorizedException('Sign in first');
  }
}
