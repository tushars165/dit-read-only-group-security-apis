import { SetMetadata } from '@nestjs/common';

export const IS_PUBLIC = 'isPublic';
export const OPTIONAL_AUTH = 'optionalAuth';

/** No access token required. */
export const Public = () => SetMetadata(IS_PUBLIC, true);

/** Access token optional: without one the request runs as role `anon`. */
export const OptionalAuth = () => SetMetadata(OPTIONAL_AUTH, true);
