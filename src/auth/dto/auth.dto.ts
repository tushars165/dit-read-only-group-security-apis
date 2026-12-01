import { ApiProperty, ApiPropertyOptional } from '@nestjs/swagger';
import { IsEmail, IsIn, IsObject, IsOptional, IsString, IsUUID, MaxLength, MinLength } from 'class-validator';

export class SignUpDto {
  @ApiProperty({ example: 'owner@example.com' })
  @IsEmail()
  @MaxLength(255)
  email: string;

  @ApiProperty({ minLength: 8, example: 'correct horse battery staple' })
  @IsString()
  @MinLength(8)
  @MaxLength(72)
  password: string;

  @ApiPropertyOptional({ example: 'Alex Morgan' })
  @IsOptional()
  @IsString()
  @MaxLength(200)
  full_name?: string;

  @ApiPropertyOptional({ example: 'Acme Security', description: 'Name of the new workspace (company)' })
  @IsOptional()
  @IsString()
  @MaxLength(200)
  company_name?: string;

  @ApiPropertyOptional({ description: 'Extra user metadata (stored in user_metadata)', type: Object })
  @IsOptional()
  @IsObject()
  data?: Record<string, unknown>;
}

export class SignInDto {
  @ApiProperty({ example: 'owner@example.com' })
  @IsEmail()
  email: string;

  @ApiProperty()
  @IsString()
  @MaxLength(200)
  password: string;
}

export class RefreshDto {
  @ApiProperty()
  @IsString()
  @MaxLength(200)
  refresh_token: string;
}

export class SignOutDto {
  @ApiPropertyOptional({ description: 'The session to end (default: the current access token\'s session)' })
  @IsOptional()
  @IsString()
  refresh_token?: string;

  @ApiPropertyOptional({ enum: ['local', 'global'], default: 'local', description: 'global ends every session of the user' })
  @IsOptional()
  @IsIn(['local', 'global'])
  scope?: 'local' | 'global';
}

export class UpdateMeDto {
  @ApiPropertyOptional({ description: 'Merged into user_metadata', type: Object })
  @IsOptional()
  @IsObject()
  data?: Record<string, unknown>;
}

export class ChangePasswordDto {
  @ApiPropertyOptional({ description: 'Required unless the account must change its temporary password' })
  @IsOptional()
  @IsString()
  current_password?: string;

  @ApiProperty({ minLength: 8 })
  @IsString()
  @MinLength(8)
  @MaxLength(72)
  password: string;
}

export class EmailDto {
  @ApiProperty()
  @IsEmail()
  email: string;
}

export class TokenDto {
  @ApiProperty()
  @IsString()
  @MaxLength(200)
  token: string;
}

export class ResetPasswordDto extends TokenDto {
  @ApiProperty({ minLength: 8 })
  @IsString()
  @MinLength(8)
  @MaxLength(72)
  password: string;
}

export class CreateEmployeeLoginDto {
  @ApiProperty()
  @IsUUID()
  employee_id: string;

  @ApiProperty({ minLength: 8, description: 'Temporary password; the user must change it at first sign-in' })
  @IsString()
  @MinLength(8)
  @MaxLength(72)
  password: string;

  @ApiPropertyOptional({ example: 'security_officer' })
  @IsOptional()
  @IsString()
  @MaxLength(100)
  role_key?: string;
}
