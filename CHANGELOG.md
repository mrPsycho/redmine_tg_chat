# Changelog

## 0.1.1 (2026-12-28)

- Fix late-attached Redmine files and email reply screenshots (`MailHandler` / `JournalDetail` / `Attachment` post-save attachment sync and catch-up).
- Ignore Telegram `/command` text when formatted as inline code, preformatted blocks, blockquotes, spoilers, or forwarded messages so code snippets cannot trigger commands like `/status`.
- Add GitHub Actions test, security audit, and `redmine.org` plugin directory synchronization workflows.

## 0.1.0 (2026-12-20)

- Initial public release with Telegram supergroup forum topic sync, encrypted credentials, smart SOCKS5/HTTP proxy rotation, webhook and background polling modes, and history importer.
