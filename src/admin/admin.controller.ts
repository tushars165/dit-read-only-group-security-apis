import { Body, Controller, HttpCode, Param, ParseUUIDPipe, Post } from '@nestjs/common';
import { ApiBearerAuth, ApiOperation, ApiTags } from '@nestjs/swagger';
import { AuthUser } from '../common/auth-user';
import { CurrentUser } from '../common/decorators/actor.decorator';
import { CreateEmployeeLoginDto } from '../auth/dto/auth.dto';
import { AdminService } from './admin.service';

@ApiTags('admin')
@ApiBearerAuth()
@Controller('admin')
export class AdminController {
  constructor(private readonly admin: AdminService) {}

  @Post('employee-logins')
  @ApiOperation({
    summary: 'Create a login for an employee',
    description:
      'Requires permission admin.users and the right to grant the role. Creates a confirmed login with a temporary password (must be changed at first sign-in), links it to the employee and grants the role (default security_officer).',
  })
  createEmployeeLogin(@CurrentUser() user: AuthUser, @Body() dto: CreateEmployeeLoginDto) {
    return this.admin.createEmployeeLogin(user, dto);
  }

  @Post('users/:id/suspend')
  @HttpCode(200)
  @ApiOperation({ summary: 'Suspend a login of your company (signs it out everywhere)' })
  suspend(@CurrentUser() user: AuthUser, @Param('id', ParseUUIDPipe) id: string) {
    return this.admin.setLoginSuspended(user, id, true);
  }

  @Post('users/:id/reactivate')
  @HttpCode(200)
  @ApiOperation({ summary: 'Re-enable a suspended login' })
  reactivate(@CurrentUser() user: AuthUser, @Param('id', ParseUUIDPipe) id: string) {
    return this.admin.setLoginSuspended(user, id, false);
  }
}
