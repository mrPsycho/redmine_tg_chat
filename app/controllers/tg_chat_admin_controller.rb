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
    winner = RedmineTgChat::ProxyRotator.new.find_working_proxy!(force_rotate: true)
    if winner
      masked = RedmineTgChat::Socks5HTTP.masked_proxy_url(winner.proxy_url)
      flash[:notice] = l(:notice_redmine_tg_chat_proxy_pinned, proxy: masked)
    else
      flash[:error] = l(:error_redmine_tg_chat_proxy_not_found)
    end
    redirect_to plugin_settings_path(:redmine_tg_chat)
  rescue StandardError => e
    flash[:error] = l(:error_redmine_tg_chat_proxy_not_found_detail,
                      message: RedmineTgChat::TelegramClient.safe_error_message(e))
    redirect_to plugin_settings_path(:redmine_tg_chat)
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
