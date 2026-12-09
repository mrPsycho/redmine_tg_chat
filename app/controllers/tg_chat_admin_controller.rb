class TgChatAdminController < ApplicationController
  before_action :require_admin

  def test_connection
    result = RedmineTgChat::TelegramClient.new.get_me
    @username = result['username'] || result[:username]

    if @username.present?
      settings = RedmineTgChat::Configuration.settings.to_h.deep_dup
      settings['bot_username'] = @username
      Setting.plugin_redmine_tg_chat = settings
      flash[:notice] = l(:notice_redmine_tg_chat_test_connection_success, username: @username)
    else
      flash[:error] = l(:error_redmine_tg_chat_test_connection)
    end
  rescue RedmineTgChat::TelegramClient::ApiError, StandardError => e
    flash[:error] = l(:error_redmine_tg_chat_test_connection_detail,
                       message: RedmineTgChat::TelegramClient.safe_error_message(e))
  ensure
    redirect_to plugin_settings_path(:redmine_tg_chat)
  end

  def set_webhook
    secret = RedmineTgChat::Configuration.ensure_webhook_secret!
    client = RedmineTgChat::TelegramClient.new
    client.set_webhook(url: RedmineTgChat::Configuration.effective_webhook_url,
                       secret_token: secret)
    commands = [
      { command: 'start_conversation', description: 'Start conversation mode' },
      { command: 'stop_conversation', description: 'Stop conversation mode' },
      { command: 'status', description: 'View or change issue status' },
      { command: 'watch', description: 'Watch the issue' },
      { command: 'help', description: 'Show available commands' }
    ]
    client.set_my_commands(commands)
    flash[:notice] = l(:notice_redmine_tg_chat_webhook_set)
  rescue RedmineTgChat::TelegramClient::ApiError, StandardError => e
    flash[:error] = l(:error_redmine_tg_chat_webhook_set,
                       message: RedmineTgChat::TelegramClient.safe_error_message(e))
  ensure
    redirect_to plugin_settings_path(:redmine_tg_chat)
  end

  def delete_webhook
    RedmineTgChat::TelegramClient.new.delete_webhook
    flash[:notice] = l(:notice_redmine_tg_chat_webhook_deleted)
  rescue RedmineTgChat::TelegramClient::ApiError, StandardError => e
    flash[:error] = l(:error_redmine_tg_chat_webhook_deleted,
                       message: RedmineTgChat::TelegramClient.safe_error_message(e))
  ensure
    redirect_to plugin_settings_path(:redmine_tg_chat)
  end

  def refresh_proxies
    result = RedmineTgChat::ProxyRotator.new.refresh_lists!
    flash[:notice] = l(:notice_redmine_tg_chat_proxies_refreshed,
                       added: result[:added], total: result[:total])
    redirect_to plugin_settings_path(:redmine_tg_chat)
  end

  def rotate_proxy
    if TgChatProxyScan.table_exists?
      scan = TgChatProxyScan.where(status: 'running').order(created_at: :desc, id: :desc).first
      if scan&.stale_running?
        scan.update!(status: 'failed', error_message: 'Proxy scan timed out', finished_at: Time.current)
        scan = nil
      end

      unless scan
        scan = TgChatProxyScan.create!(
          status: 'running',
          max_candidates: RedmineTgChat::Configuration.proxy_max_candidates_per_scan,
          started_at: Time.current,
          processed_log: '[]'
        )
        TgChatFindProxyJob.perform_later(scan.id)
      end

      respond_to do |format|
        format.json { render json: build_proxy_scan_payload(scan) }
        format.html do
          redirect_to plugin_settings_path(:redmine_tg_chat),
                      notice: l(:notice_redmine_tg_chat_proxy_scan_started)
        end
      end
    else
      respond_to do |format|
        format.json { render json: { error: 'Proxy scan migrations are not installed' }, status: :unprocessable_entity }
        format.html do
          redirect_to plugin_settings_path(:redmine_tg_chat),
                      alert: l(:text_redmine_tg_chat_proxy_migration_required)
        end
      end
    end
  end

  def proxy_scan_status
    scan = if TgChatProxyScan.table_exists?
             TgChatProxyScan.find_by(id: params[:scan_id]) if params[:scan_id].present?
             scan = TgChatProxyScan.latest_active_or_recent unless scan
             scan
           end

    active_entry = TgChatProxyEntry.active_entry if TgChatProxyEntry.table_exists?
    stats = TgChatProxyEntry.table_exists? ? TgChatProxyEntry.stats : nil

    render json: {
      scan: scan&.as_status_json,
      active_proxy: RedmineTgChat::Configuration.masked_proxy_url,
      active_since: active_entry&.last_succeeded_at&.iso8601,
      stats: stats
    }
  end

  private

  def build_proxy_scan_payload(scan)
    {
      scan: scan&.as_status_json,
      active_proxy: RedmineTgChat::Configuration.masked_proxy_url,
      active_since: (TgChatProxyEntry.active_entry.last_succeeded_at.iso8601 if TgChatProxyEntry.table_exists? && TgChatProxyEntry.active_entry&.last_succeeded_at),
      stats: (TgChatProxyEntry.stats if TgChatProxyEntry.table_exists?)
    }
  end

  def ensure_bot_user
    user = RedmineTgChat::Configuration.ensure_fallback_bot_user!
    flash[:notice] = l(:notice_redmine_tg_chat_bot_user_ready, login: user.login)
  rescue StandardError => e
    flash[:error] = l(:error_redmine_tg_chat_bot_user_ready,
                       message: RedmineTgChat::TelegramClient.safe_error_message(e))
  ensure
    redirect_to plugin_settings_path(:redmine_tg_chat)
  end
end
