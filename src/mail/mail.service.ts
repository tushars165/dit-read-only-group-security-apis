import { Injectable, Logger } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { createTransport, Transporter } from 'nodemailer';
import { AppConfig } from '../config/configuration';

/** Sends transactional email over SMTP; without SMTP_URL it logs the message (development). */
@Injectable()
export class MailService {
  private readonly logger = new Logger(MailService.name);
  private readonly transport: Transporter | null;
  private readonly from: string;
  private readonly production: boolean;

  constructor(config: ConfigService<AppConfig, true>) {
    const mail = config.get('mail', { infer: true });
    this.transport = mail.smtpUrl ? createTransport(mail.smtpUrl) : null;
    this.from = mail.from;
    this.production = config.get('env', { infer: true }) === 'production';
  }

  async send(to: string, subject: string, text: string) {
    if (!this.transport) {
      if (this.production) this.logger.warn(`SMTP_URL not set; email "${subject}" was not sent`);
      else this.logger.log(`[dev mail] to=${to} subject="${subject}"\n${text}`);
      return;
    }
    try {
      await this.transport.sendMail({ from: this.from, to, subject, text });
    } catch (err) {
      this.logger.error(`sending "${subject}" failed: ${(err as Error).message}`);
    }
  }
}
