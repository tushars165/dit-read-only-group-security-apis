import { Body, Controller, Delete, Get, HttpCode, Param, ParseUUIDPipe, Patch, Post, Req } from '@nestjs/common';
import { ApiBearerAuth, ApiOperation, ApiTags } from '@nestjs/swagger';
import { Throttle } from '@nestjs/throttler';
import { Request } from 'express';
import { AuthUser } from '../common/auth-user';
import { CurrentUser } from '../common/decorators/actor.decorator';
import { Public } from '../common/decorators/public.decorator';
import { AuthService, RequestMeta } from './auth.service';
import {
  ChangePasswordDto,
  EmailDto,
  RefreshDto,
  ResetPasswordDto,
  SignInDto,
  SignOutDto,
  SignUpDto,
  TokenDto,
  UpdateMeDto,
} from './dto/auth.dto';
import { DatabaseService } from '../database/database.service';
import { ANON } from '../common/auth-user';

const meta = (req: Request): RequestMeta => ({ userAgent: req.headers['user-agent'], ip: req.ip });

// Sign-in style endpoints get a tighter rate limit than the rest of the API.
const AUTH_LIMIT = { default: { limit: Number(process.env.THROTTLE_AUTH_LIMIT ?? 20), ttl: 60_000 } };

@ApiTags('auth')
@Controller('auth')
export class AuthController {
  constructor(
    private readonly auth: AuthService,
    private readonly db: DatabaseService,
  ) {}

  @Public()
  @Throttle(AUTH_LIMIT)
  @Post('signup')
  @ApiOperation({
    summary: 'Create an account',
    description:
      'Creates a login. The database provisions a new workspace (named after company_name) with the caller as agency owner, or — when the company accepts sign-ups — joins the existing company with no access until an admin assigns a role.',
  })
  signUp(@Body() dto: SignUpDto, @Req() req: Request) {
    return this.auth.signUp(dto, meta(req));
  }

  @Public()
  @Get('signup-mode')
  @ApiOperation({ summary: 'Whether new sign-ups join an existing company instead of creating a workspace' })
  async signupMode() {
    const joinExisting = await this.db
      .as(ANON, (db) => db.query('select public.signups_join_existing_company() as v'))
      .then((r) => r.rows[0]?.v === true)
      .catch(() => false);
    return { join_existing_company: joinExisting };
  }

  @Public()
  @Throttle(AUTH_LIMIT)
  @Post('login')
  @HttpCode(200)
  @ApiOperation({ summary: 'Sign in with email and password', description: 'Returns an access token (Bearer) and a refresh token.' })
  login(@Body() dto: SignInDto, @Req() req: Request) {
    return this.auth.signIn(dto.email, dto.password, meta(req));
  }

  @Public()
  @Throttle(AUTH_LIMIT)
  @Post('refresh')
  @HttpCode(200)
  @ApiOperation({ summary: 'Exchange a refresh token for a new session (the refresh token rotates)' })
  refresh(@Body() dto: RefreshDto, @Req() req: Request) {
    return this.auth.refresh(dto.refresh_token, meta(req));
  }

  @ApiBearerAuth()
  @Post('logout')
  @HttpCode(200)
  @ApiOperation({ summary: 'Sign out this session, or every session with scope=global' })
  logout(@CurrentUser() user: AuthUser, @Body() dto: SignOutDto) {
    return this.auth.signOut(user, dto.refresh_token, dto.scope);
  }

  @ApiBearerAuth()
  @Get('me')
  @ApiOperation({ summary: 'Current user, profile, effective permissions and companies' })
  me(@CurrentUser() user: AuthUser) {
    return this.auth.me(user);
  }

  @ApiBearerAuth()
  @Patch('me')
  @ApiOperation({ summary: 'Update user metadata (merged)' })
  updateMe(@CurrentUser() user: AuthUser, @Body() dto: UpdateMeDto) {
    return this.auth.updateMetadata(user, dto.data);
  }

  @ApiBearerAuth()
  @Throttle(AUTH_LIMIT)
  @Post('change-password')
  @HttpCode(200)
  @ApiOperation({
    summary: 'Change password',
    description: 'Signs out every other session and returns a fresh one. Accounts with a temporary password may omit current_password.',
  })
  changePassword(@CurrentUser() user: AuthUser, @Body() dto: ChangePasswordDto, @Req() req: Request) {
    return this.auth.changePassword(user, dto.current_password, dto.password, meta(req));
  }

  @Public()
  @Throttle(AUTH_LIMIT)
  @Post('forgot-password')
  @HttpCode(200)
  @ApiOperation({ summary: 'Email a password reset link (always succeeds)' })
  forgotPassword(@Body() dto: EmailDto) {
    return this.auth.forgotPassword(dto.email);
  }

  @Public()
  @Throttle(AUTH_LIMIT)
  @Post('reset-password')
  @HttpCode(200)
  @ApiOperation({ summary: 'Set a new password with the token from the reset email' })
  resetPassword(@Body() dto: ResetPasswordDto, @Req() req: Request) {
    return this.auth.resetPassword(dto.token, dto.password, meta(req));
  }

  @Public()
  @Throttle(AUTH_LIMIT)
  @Post('verify-email')
  @HttpCode(200)
  @ApiOperation({ summary: 'Confirm an email address with the token from the confirmation email' })
  verifyEmail(@Body() dto: TokenDto, @Req() req: Request) {
    return this.auth.verifyEmail(dto.token, meta(req));
  }

  @Public()
  @Throttle(AUTH_LIMIT)
  @Post('resend-confirmation')
  @HttpCode(200)
  @ApiOperation({ summary: 'Send the confirmation email again (always succeeds)' })
  resendConfirmation(@Body() dto: EmailDto) {
    return this.auth.resendConfirmation(dto.email);
  }

  @ApiBearerAuth()
  @Get('sessions')
  @ApiOperation({ summary: 'Active sessions of the current user' })
  sessions(@CurrentUser() user: AuthUser) {
    return this.auth.sessions(user);
  }

  @ApiBearerAuth()
  @Delete('sessions/:id')
  @ApiOperation({ summary: 'Sign out one session' })
  revokeSession(@CurrentUser() user: AuthUser, @Param('id', ParseUUIDPipe) id: string) {
    return this.auth.revokeSession(user, id);
  }
}
