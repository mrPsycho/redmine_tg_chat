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
    settings = RedmineTgChat::Configuration.settings.to_h.deep_dup
    settings['receive_mode'] = 'webhook'
    Setting.plugin_redmine_tg_chat = settings
    secret = RedmineTgChat::Configuration.ensure_webhook_secret!
    client = RedmineTgChat::TelegramClient.new
    RedmineTgChat::Configuration.sync_bot_username!(client)
    client.set_webhook(url: RedmineTgChat::Configuration.effective_webhook_url,
                       secret_token: secret)
    commands = [
      { command: 'reply', description: 'Post a public reply to Redmine' },
      { command: 'note', description: 'Save a private internal note' },
      { command: 'start_conversation', description: 'Start conversation mode' },
      { command: 'stop_conversation', description: 'Stop conversation mode' },
      { command: 'status', description: 'View or change issue status' },
      { command: 'assign', description: 'View or change issue assignee' },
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

  def enable_polling
    settings = RedmineTgChat::Configuration.settings.to_h.deep_dup
    settings['receive_mode'] = 'polling'
    Setting.plugin_redmine_tg_chat = settings

    client = RedmineTgChat::TelegramClient.new
    RedmineTgChat::Configuration.sync_bot_username!(client)
    client.delete_webhook(drop_pending_updates: false)
    commands = [
      { command: 'reply', description: 'Post a public reply to Redmine' },
      { command: 'note', description: 'Save a private internal note' },
      { command: 'start_conversation', description: 'Start conversation mode' },
      { command: 'stop_conversation', description: 'Stop conversation mode' },
      { command: 'status', description: 'View or change issue status' },
      { command: 'watch', description: 'Watch the issue' },
      { command: 'help', description: 'Show available commands' }
    ]
    client.set_my_commands(commands)
    RedmineTgChat.ensure_background_poller_started
    flash[:notice] = l(:notice_redmine_tg_chat_polling_enabled)
  rescue RedmineTgChat::TelegramClient::ApiError, StandardError => e
    flash[:error] = l(:error_redmine_tg_chat_polling_enabled,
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
    overrides = unsaved_proxy_settings
    scan = active_or_create_proxy_scan(
      overrides['proxy_max_candidates_per_scan']
    )
    encrypted_token = unsaved_encrypted_bot_token
    overrides['bot_token_encrypted'] = encrypted_token if encrypted_token.present?

    begin
      TgChatFindProxyJob.perform_later(scan.id, overrides)
    rescue StandardError => e
      mark_proxy_scan_failed(scan, RedmineTgChat::TelegramClient.safe_error_message(e))
      render_proxy_scan_error(scan, :service_unavailable)
      return
    end

    if request.xhr? || request.format.json? || request.content_type.to_s.include?('application/json')
      render json: build_proxy_scan_payload(scan)
      return
    end

    respond_to do |format|
      format.json { render json: build_proxy_scan_payload(scan) }
      format.html do
        redirect_to plugin_settings_path(:redmine_tg_chat),
                    notice: l(:notice_redmine_tg_chat_proxy_scan_started)
      end
    end
  end

  def proxy_scan_status
    begin
      scan = find_proxy_scan(params[:scan_id])

      active_entry = TgChatProxyEntry.active_entry if TgChatProxyEntry.table_exists?
      stats = TgChatProxyEntry.table_exists? ? TgChatProxyEntry.stats : nil
      if RedmineTgChat::Configuration.proxy_rotation_enabled? &&
         (active_entry.nil? || stats[:active].to_i.zero?)
        ensure_background_proxy_scan
      end

      render json: {
        scan: scan&.as_status_json,
        active_proxy: RedmineTgChat::Configuration.active_proxy_url.present? ?
                        RedmineTgChat::Socks5HTTP.mask_proxy_url(RedmineTgChat::Configuration.active_proxy_url) : nil,
        active_since: active_entry&.last_succeeded_at&.iso8601,
        stats: stats
      }
    rescue StandardError => e
      render json: { error: RedmineTgChat::TelegramClient.safe_error_message(e) },
             status: :service_unavailable
    end
  end

  private

  def build_proxy_scan_payload(scan)
    active_since = if TgChatProxyEntry.table_exists?
                     entry = TgChatProxyEntry.active_entry
                     entry&.last_succeeded_at&.iso8601
                   else
                     nil
                   end
    {
      scan: scan&.as_status_json,
      active_proxy: RedmineTgChat::Configuration.active_proxy_url.present? ?
                      RedmineTgChat::Socks5HTTP.mask_proxy_url(RedmineTgChat::Configuration.active_proxy_url) : nil,
      active_since: active_since,
      stats: (TgChatProxyEntry.stats if TgChatProxyEntry.table_exists?)
    }
  end

  def render_proxy_scan_error(scan, status)
    payload = build_proxy_scan_payload(scan)
    payload[:error] = scan.error_message
    respond_to do |format|
      format.json { render json: payload, status: status }
      format.html do
        redirect_to plugin_settings_path(:redmine_tg_chat),
                    alert: scan.error_message
      end
    end
  end

  def unsaved_proxy_settings
    source = params[:settings].is_a?(ActionController::Parameters) ? params[:settings] : params
    settings = source.respond_to?(:to_unsafe_h) ? source.to_unsafe_h : source.to_h
    overrides = {}
    overrides['proxy_list_urls'] = settings['proxy_list_urls'].to_s if settings['proxy_list_urls'].present?
    if settings['proxy_probe_timeout'].present?
      overrides['proxy_probe_timeout'] = settings['proxy_probe_timeout'].to_i
    end
    if settings['proxy_scan_max_candidates'].present?
      overrides['proxy_max_candidates_per_scan'] = settings['proxy_scan_max_candidates'].to_i
    elsif settings['proxy_max_candidates_per_scan'].present?
      overrides['proxy_max_candidates_per_scan'] = settings['proxy_max_candidates_per_scan'].to_i
    end
    overrides
  end

  def unsaved_encrypted_bot_token
    source = params[:settings].is_a?(ActionController::Parameters) ? params[:settings] : params
    raw_token = source[:bot_token].to_s
    return nil if raw_token.blank?

    RedmineTgChat::SecretStore.encrypt(raw_token)
  end

  def active_or_create_proxy_scan(max_candidates)
    if TgChatProxyScan.table_exists?
      scan = TgChatProxyScan.where(status: 'running').order(created_at: :desc, id: :desc).first
      if scan&.stale_running?
        scan.expire_if_stale!
        scan = nil
      end
      return scan if scan

      TgChatProxyScan.create!(
        status: 'running',
        max_candidates: max_candidates || RedmineTgChat::Configuration.proxy_max_candidates_per_scan,
        started_at: Time.current,
        processed_log: '[]'
      )
    else
      scan = RedmineTgChat::InMemoryProxyScanStore.latest
      scan = nil unless scan&.status == 'running'
      if scan&.stale_running?
        scan.mark_timed_out!
        scan = nil
      end
      scan || RedmineTgChat::InMemoryProxyScanStore.create_running!(
        max_candidates: max_candidates || RedmineTgChat::Configuration.proxy_max_candidates_per_scan
      )
    end
  end

  def find_proxy_scan(scan_id)
    if TgChatProxyScan.table_exists?
      scan = scan_id.present? ? TgChatProxyScan.find_by(id: scan_id) : TgChatProxyScan.latest_active_or_recent
      scan&.expire_if_stale!
      scan
    elsif scan_id.present?
      RedmineTgChat::InMemoryProxyScanStore.find(scan_id)
    else
      RedmineTgChat::InMemoryProxyScanStore.latest
    end
  end

  def ensure_background_proxy_scan
    return unless TgChatProxyScan.table_exists?
    running = TgChatProxyScan.where(status: 'running').order(created_at: :desc, id: :desc).first
    return if running && !running.stale_running?

    running.expire_if_stale! if running&.stale_running?
    scan = active_or_create_proxy_scan(RedmineTgChat::Configuration.proxy_max_candidates_per_scan)
    TgChatFindProxyJob.perform_later(scan.id)
  rescue StandardError
    nil
  end

  def mark_proxy_scan_failed(scan, message)
    if scan.respond_to?(:update!)
      scan.update!(status: 'failed', error_message: message, finished_at: Time.current)
    else
      scan.mark_failed!(message)
    end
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
