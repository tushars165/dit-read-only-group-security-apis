import { ArgumentsHost, Catch, ExceptionFilter, HttpException, HttpStatus, Logger } from '@nestjs/common';
import { Response } from 'express';
import { STATUS_CODES } from 'node:http';

const reason = (status: number) => STATUS_CODES[status] ?? 'Error';

interface PgError {
  code?: string;
  message: string;
  detail?: string;
  hint?: string;
  constraint?: string;
  column?: string;
  table?: string;
}

const PG_STATUS: Record<string, number> = {
  '23505': HttpStatus.CONFLICT, // unique_violation
  '23503': HttpStatus.CONFLICT, // foreign_key_violation
  '23P01': HttpStatus.CONFLICT, // exclusion_violation (e.g. double booking)
  '23502': HttpStatus.BAD_REQUEST, // not_null_violation
  '23514': HttpStatus.BAD_REQUEST, // check_violation
  '22P02': HttpStatus.BAD_REQUEST, // invalid_text_representation (bad uuid/number)
  '22007': HttpStatus.BAD_REQUEST, // invalid_datetime_format
  '22008': HttpStatus.BAD_REQUEST, // datetime_field_overflow
  '22003': HttpStatus.BAD_REQUEST, // numeric_value_out_of_range
  '22001': HttpStatus.BAD_REQUEST, // string_data_right_truncation
  '22023': HttpStatus.BAD_REQUEST, // invalid_parameter_value
  '22004': HttpStatus.BAD_REQUEST, // null_value_not_allowed
  '2201B': HttpStatus.BAD_REQUEST, // invalid regex
  '42501': HttpStatus.FORBIDDEN, // insufficient_privilege / RLS
  '42883': HttpStatus.BAD_REQUEST, // undefined_function (wrong argument types)
  '42703': HttpStatus.BAD_REQUEST, // undefined_column
  '42804': HttpStatus.BAD_REQUEST, // datatype_mismatch
  '22P05': HttpStatus.BAD_REQUEST,
  '57014': HttpStatus.SERVICE_UNAVAILABLE, // statement timeout
  '40001': HttpStatus.CONFLICT, // serialization failure
  '40P01': HttpStatus.CONFLICT, // deadlock
  P0001: HttpStatus.BAD_REQUEST, // raise exception in our functions
  P0002: HttpStatus.NOT_FOUND, // no_data_found
  // Codes the database functions raise on purpose:
  '02000': HttpStatus.NOT_FOUND, // "Trip not found", "Vehicle not found", …
  '28000': HttpStatus.UNAUTHORIZED, // "Not signed in"
  RS001: HttpStatus.UNPROCESSABLE_ENTITY, // roster rule warning: "Needs a reason to save: …" (the app shows it and asks for a reason)
};

const FRIENDLY: Record<string, string> = {
  '23505': 'A record with the same unique value already exists.',
  '23503': 'This record is linked to another record that no longer exists or belongs elsewhere.',
  '23P01': 'This overlaps with an existing record.',
  '23514': 'One of the values is outside the allowed range.',
  '23502': 'A required value is missing.',
  '42501': "You don't have permission to do that.",
  '22P02': 'One of the values has the wrong format.',
};

const RAW_DB_MESSAGE = /violates|duplicate key value|null value in column|new row for relation|permission denied for/i;

const isPgError = (e: unknown): e is PgError =>
  !!e && typeof e === 'object' && typeof (e as PgError).code === 'string' && 'severity' in (e as object);

/**
 * One error shape for the whole API:
 * { statusCode, error, message, code?, details?, hint? }
 * Database errors keep their SQLSTATE in `code`; messages raised by the
 * database functions (RAISE EXCEPTION) are passed through as written.
 */
@Catch()
export class AllExceptionsFilter implements ExceptionFilter {
  private readonly logger = new Logger('HTTP');

  catch(exception: unknown, host: ArgumentsHost) {
    const res = host.switchToHttp().getResponse<Response>();
    if (res.headersSent) return;

    if (exception instanceof HttpException) {
      const status = exception.getStatus();
      const body = exception.getResponse();
      const message = typeof body === 'string' ? body : ((body as { message?: unknown }).message ?? exception.message);
      res.status(status).json({ statusCode: status, error: reason(status), message });
      return;
    }

    if (isPgError(exception)) {
      const code = exception.code!;
      const status = PG_STATUS[code] ?? (code.startsWith('22') || code.startsWith('23') ? 400 : 500);
      const written = !RAW_DB_MESSAGE.test(exception.message) ? exception.message : null;
      const message = status >= 500 ? 'Database error' : (written ?? FRIENDLY[code] ?? exception.message);
      if (status >= 500) this.logger.error(`pg ${code}: ${exception.message}`);
      res.status(status).json({
        statusCode: status,
        error: reason(status),
        message,
        code,
        details: status < 500 ? (exception.detail ?? exception.constraint ?? null) : null,
        hint: status < 500 ? (exception.hint ?? null) : null,
      });
      return;
    }

    const err = exception as Error & { status?: number; expose?: boolean };
    if (typeof err?.status === 'number' && err.status >= 400 && err.status < 500 && err.expose) {
      // body-parser errors (malformed JSON, payload too large)
      res.status(err.status).json({ statusCode: err.status, error: reason(err.status), message: err.message });
      return;
    }
    this.logger.error(err?.stack ?? String(exception));
    res.status(500).json({ statusCode: 500, error: 'Internal Server Error', message: 'Unexpected error' });
  }
}
