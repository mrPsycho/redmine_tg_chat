# Redmine TG Chat

Redmine TG Chat connects Redmine projects and issues with Telegram supergroup forum topics. It synchronizes issue creation, journals, attachments, and Telegram commands while keeping bot credentials encrypted in the Redmine database.

## Features and flow rules

- Creates a Telegram forum topic when a new issue is created, if topic auto-create is enabled for the project.
- Mirrors enabled Redmine issue journals and attachments into the linked Telegram topic.
- Closing or reopening a Redmine issue closes or reopens its linked Telegram forum topic. An optional auto-delete setting removes only expired closed Telegram topics while keeping the Redmine issue closed.
- Optionally enables bidirectional conversation mode for a topic:
  - `/start_conversation` enables Telegram-to-Redmine notes.
  - `/stop_conversation` pauses Telegram-to-Redmine notes.
  - `/reply <text>` posts a public Redmine comment.
  - `/note <text>` posts a private Redmine internal note.
  - `/status` shows the current status and allowed statuses.
  - `/status <value>` changes the issue status when allowed for the mapped or fallback user.
  - `/assign [target]` shows assignees or assigns `me`, a user, or `none`.
  - `/watch` adds the mapped Redmine user as an issue watcher.
  - `/help` lists the available commands.
- Maps Telegram usernames to Redmine users through My account preferences.
- Uses a fallback `telegram_bot` Redmine user when a Telegram sender has no mapping or account.
- Prevents duplicate synchronization with a synced-message record for Telegram and Redmine events.
- Runs synchronization jobs through ActiveJob, which can use Solid Queue or another configured queue backend.

## Continuous Integration & redmine.org Auto-Sync

GitHub Actions runs automated tests for Ruby 3.2, 3.3, and 3.4 in `.github/workflows/ci.yml`. The `bin/security_audit` script validates Ruby and ERB syntax, scans the application for unsafe execution and SQL patterns, checks authentication guards and leaked secrets, and is also run by CI. Brakeman, Gitleaks, and Trivy provide additional security checks.

The `.github/workflows/redmine_org_sync.yml` workflow validates and synchronizes the plugin metadata and version to `https://www.redmine.org/plugins/redmine_tg_chat` after relevant pushes, tags, releases, or manual runs. Configure repository secrets `REDMINE_ORG_USERNAME` and `REDMINE_ORG_PASSWORD`, or set `REDMINE_ORG_SESSION_COOKIE` instead when the account requires 2FA. The `_redmine_session` cookie is only an alternative login mechanism and must remain secret.

Run `./bin/sync_redmine_org --check` offline, `./bin/sync_redmine_org --render` to inspect generated Textile, or `./bin/sync_redmine_org --dry-run` to inspect live planned changes without submitting them.

## Compatibility

- Redmine 5.x, 6.x, and 7.x.
- Rails 6.1 through 8.1.
- Ruby 3.1 through 4.0.
- ActiveJob with the Redmine application's configured queue adapter, including Solid Queue.

The Telegram integration uses Ruby's built-in `Net::HTTP` client instead of `Stajor/telegram-ruby` 0.3.4. This avoids the dependency's compatibility and API/runtime constraints and keeps the plugin usable across the supported Redmine, Rails, and Ruby combinations. Telegram API requests are sent directly to `https://api.telegram.org` and file downloads use the same Telegram Bot API.

## Installation

1. Install the plugin under the Redmine `plugins` directory as `plugins/redmine_tg_chat`.
2. Restart Redmine or reload plugins as required by the deployment.
3. From the Redmine root directory (for example, `~/redmine`, not `~/redmine/plugins/redmine_tg_chat`) run database migrations:

```bash
bundle exec rake redmine:plugins:migrate NAME=redmine_tg_chat RAILS_ENV=production
```

4. Restart the Redmine application and background worker.

## Telegram bot and supergroup setup

1. Create or select a bot with BotFather.
2. Copy the bot token.
3. Create a Telegram supergroup and enable **Forum Topics** (Topics) in the supergroup settings.
4. Add the bot to the supergroup and promote it to an administrator.
5. Grant the bot the **Manage Topics** permission. The bot needs this permission to create and manage issue topics.
6. Disable **Group Privacy** mode in BotFather (`/setprivacy`) for the bot. This is required so the bot receives `/start_conversation` and all other topic messages; otherwise Telegram can omit normal topic messages from the webhook.
7. Decide whether to use a public webhook or optional long polling.

The webhook route is:

```text
https://<redmine-host>/redmine_tg_chat/webhook
```

## Topic names and receive modes

Telegram topic names use `<project_slug>/<issue_id>: <subject>`. If the issue subject is blank or whitespace-only, the name keeps the trailing `": "`. Projectless issues use `"<issue_id>: <subject>"`. Names are limited to Telegram's 128-character maximum.

The plugin defaults to built-in polling with the configured proxy pool. In **Administration → Plugins → redmine_tg_chat → Configure**, choose **Polling (via proxy / outbound)** or **Webhook (inbound HTTPS)**. **Enable Built-in Polling** deletes the Telegram webhook without dropping pending updates, registers bot commands, and starts the supervised poller in web server workers. The offset is persisted in `Rails.root/tmp/redmine_tg_chat_poll_offset`; only one worker holds the poller file lock at a time.

## Configure in Redmine

Open **Administration → Plugins → redmine_tg_chat → Configure**.

- Enter the Telegram Bot Token.
- Optionally set a public Webhook URL. The plugin defaults to `Setting.protocol`, `Setting.host_name`, and `/redmine_tg_chat/webhook`.
- Optionally enter a Webhook Secret Token. **Set Webhook** can create a strong secret automatically.
- Use **Test Connection** to verify the token and fill in the bot username.
- Select or create the fallback `telegram_bot` Redmine user.
- Configure whether new topics start with conversation mode enabled.
- Use **Register Webhook & Bot Commands** to register the webhook and `/start_conversation`, `/stop_conversation`, `/status`, `/watch`, and `/help` command descriptions.
- Use **Delete Webhook** to remove the Telegram webhook.

The bot token and webhook secret are encrypted in the Redmine `settings` table with `ActiveSupport::MessageEncryptor` and a key derived from `Rails.application.secret_key_base`. They are never stored as plaintext by the plugin. The active working proxy is stored in the proxy pool table and credentials are masked in the UI and logs. The plugin does not store secrets in files or environment variables.

## Proxy & Custom API Endpoint

Configure an optional Telegram API base URL in **Administration → Plugins → redmine_tg_chat → Configure**. Leave it blank to use `https://api.telegram.org`. The base URL is used for Bot API requests and file downloads.

The Configure page no longer has a manual Proxy URL field. The supported proxy pool and active proxy are managed by smart rotation. A pool proxy may use:

- `http://[user:pass@]host[:port]`
- `https://[user:pass@]host[:port]` for a TLS-wrapped HTTP proxy with `CONNECT`
- `socks5://[user:pass@]host[:port]` for local target-IP or domain resolution
- `socks5h://[user:pass@]host[:port]` for SOCKS5 remote DNS resolution

`socks5h://` always sends the Telegram API hostname to the proxy as a domain name, so the proxy performs DNS resolution. Use it when local DNS is poisoned or blocked. Proxy credentials are encrypted and the settings page displays only a masked `scheme://host:port` form.

Telegram MTProxy is the MTProto protocol and is not an HTTP or SOCKS5 proxy. It cannot proxy the HTTPS Bot API directly; use one of the supported HTTP, HTTPS, SOCKS5, or SOCKS5h URLs above.

## Smart Proxy Rotation

Smart proxy rotation maintains a pool of verified working proxies and rotates a new working proxy into each Telegram Bot API request. Verified proxies are selected round-robin, excluding the immediately previous proxy when alternatives exist. On transport failures such as timeouts, connection resets, proxy failures, or transport-level Telegram errors, the plugin immediately tries another working proxy. Telegram JSON API errors do not invalidate a proxy because they prove the request reached Telegram.

Telegram JSON API errors such as `400`, `401`, `403`, `404`, and `429` do not trigger proxy rotation because they prove that the request reached Telegram. Only transport/proxy failures invalidate the sticky proxy.

The default proxy list URLs are sourced from [`iplocate/free-proxy-list`](https://github.com/iplocate/free-proxy-list):

```text
https://raw.githubusercontent.com/iplocate/free-proxy-list/main/protocols/socks5.txt
https://raw.githubusercontent.com/iplocate/free-proxy-list/main/all-proxies.txt
```

Bare `host:port` entries are converted according to the list filename: SOCKS5 lists become `socks5h://`, HTTP lists become `http://`, and HTTPS lists become `https://`. Public `socks5://` entries are upgraded to `socks5h://` so Telegram hostnames are resolved through the proxy rather than locally.

In **Administration → Plugins → redmine_tg_chat → Configure**, enable smart proxy rotation and adjust the proxy list URLs, probe timeout, and maximum candidates per scan. **Refresh proxy lists** imports and reconciles the pool. **Find working proxy** starts an asynchronous background scan: the page shows the processed proxy addresses live, their success/failure status, error reason, and probe duration. The winning proxy is automatically saved and displayed as the read-only active working proxy. Pool status shows the active masked proxy, last success time, and total/active/unchecked/failed counts. There is no manual Proxy URL field.

After installing or upgrading this plugin, change to the Redmine root directory (not the plugin directory) and run the normal Redmine plugin migration to create `tg_chat_proxy_entries` and `tg_chat_proxy_scans`:

```bash
bundle exec rake redmine:plugins:migrate NAME=redmine_tg_chat RAILS_ENV=production
```

When updating plugin settings, leave a secret password field blank to preserve the existing encrypted value. Use the clear checkbox to remove a configured secret.

Keep local Redmine connection credentials in `.redmine`; it is intentionally ignored by Git. After a plugin update or a production reload, restart Puma and verify the **Project Settings → Telegram Chat** tab. The plugin applies its patches directly at load time and again through Rails' reload hook.

## Deployment helper

Use `./bin/deploy` to pull this plugin, migrate it in production, touch Redmine's restart file, restart an active Redmine/Puma/Unicorn service if passwordless sudo is available, and show the deployed SHA and recent production log. Set `REDMINE_SSH_TARGET` (for example `redmine@example.com`) or keep a supported SSH target in `.redmine`.

```bash
./bin/deploy
./bin/deploy --logs 50
./bin/deploy --status
```

## Project subscription setup

1. Open a Redmine project and enable the **Redmine TG Chat** project module.
2. Open **Project Settings → Telegram Chat**.
3. Enable the integration and enter the Telegram supergroup chat ID, for example `-1001234567890`.
4. Choose whether to automatically create a Telegram topic for newly created issues.
5. Choose whether Redmine comments and attachments should be replicated into Telegram topics.
6. Save the settings.

Disabling the subscription with no chat ID removes or disables the subscription cleanly.

## User profile setup

Ask each Telegram user to open **My account → Preferences** and enter their Telegram username without the `@` prefix. Administrators can set or view the same field in **Administration → Users → user → Preferences**.

The value is normalized and linked to `TgChatUserMapping`, allowing `/watch` and mapped conversation messages to use the correct Redmine user.

## Telegram bot commands

| Command | Purpose |
| --- | --- |
| `/start_conversation` | Start sending messages from the linked Telegram topic to the Redmine issue as comments. |
| `/stop_conversation` | Pause sending Telegram topic messages to Redmine. |
| `/reply <text>` | Post a public comment to the issue, with optional attachments or a replied-to message. |
| `/note <text>` | Post a private internal Redmine note, with optional attachments or a replied-to message. |
| `/status` | Show the issue's current status and statuses allowed for the sender. |
| `/status <value>` | Change the issue status when the value is allowed. |
| `/assign [target]` | Show the assignee and assignable users, or assign `me`, a user, or `none`. |
| `/watch` | Add the mapped Redmine user as a watcher on the issue. |
| `/help` | Show the command summary. |

Bot commands are registered with Telegram through **Register Webhook & Bot Commands**.

## Webhooks and long polling

Webhook mode is recommended for production. Telegram sends updates to the configured public Redmine webhook URL, and Redmine queues them through `TgChatProcessUpdateJob` after verifying `X-Telegram-Bot-Api-Secret-Token`.

Long polling is available for development or deployments that cannot receive inbound HTTPS requests:

```bash
bundle exec rake redmine_tg_chat:poll RAILS_ENV=production
```

Polling uses `OFFSET` when an explicit starting offset is needed:

```bash
bundle exec rake redmine_tg_chat:poll OFFSET=123 RAILS_ENV=production
```

Do not run webhook mode and long polling concurrently for the same bot, because Telegram may deliver updates to only one receive mechanism and concurrent consumers can complicate update handling.

## Uninstall

1. Open **Administration → Plugins**, disable or remove the plugin from the deployment.
2. Remove the Telegram webhook before uninstalling:

```text
Administration → Plugins → redmine_tg_chat → Configure → Delete Webhook
```

3. Downgrade or remove the plugin migrations:

```bash
bundle exec rake redmine:plugins:migrate NAME=redmine_tg_chat VERSION=0 RAILS_ENV=production
```

4. Restart Redmine and any ActiveJob worker processes.
5. Remove the `plugins/redmine_tg_chat` directory if it is no longer needed.

## License

This plugin is provided **as-is**, without any guarantee or warranty. You have permission to do whatever is needed with it. See [LICENSE](LICENSE) for the BSD Zero Clause License (0BSD) terms.

Donations are appreciated but never required: https://buymeacoffee.com/mrpsycho
