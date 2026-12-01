import { Injectable, NotFoundException, PipeTransform } from '@nestjs/common';
import { isModule, MODULES } from '../../registry/registry';

/** 404 for a path segment that isn't one of the API modules. */
@Injectable()
export class ModuleNamePipe implements PipeTransform<string, string> {
  transform(value: string): string {
    if (!isModule(value)) throw new NotFoundException(`Unknown module "${value}". Modules: ${MODULES.join(', ')}`);
    return value;
  }
}
