Redmine::Plugin.register :redmine_tg_chat do
  name 'Redmine TG Chat'
  author 'mrpsycho'
  description 'Telegram chat integration for Redmine issues'
  version '0.1.0'
  url 'https://github.com/mrpsycho/redmine_tg_chat'
  requires_redmine version_or_higher: '5.0.0'

  settings default: {
    'bot_token_encrypted' => '',
    'webhook_secret_encrypted' => '',
    'bot_username' => '',
    'fallback_user_id' => '',
    'webhook_url' => '',
    'api_base_url' => '',
    'proxy_rotation_enabled' => '0',
    'proxy_list_urls' => "https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/socks5.txt\nhttps://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/protocols/socks5/data.txt\nhttps://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/socks5.txt",
    'proxy_probe_timeout' => '4',
    'proxy_max_candidates_per_scan' => '40',
    'default_conversation_active' => '0'
  }, partial: 'settings/redmine_tg_chat'

  project_module :redmine_tg_chat do
    permission :manage_redmine_tg_chat,
               { tg_chat_project_settings: [:update] },
               require: :loggedin
  end
end

Rails.autoloaders.main.inflector.inflect(
  'socks5_http' => 'Socks5HTTP'
)

require_relative 'lib/redmine_tg_chat.rb'

RedmineTgChat.apply_patches!

Rails.configuration.to_prepare do
  RedmineTgChat.apply_patches!
end

# Redmine 6/Rails 7.2 emits this warning unless Rails 8 time semantics are opted in.
# It is a core Rails compatibility setting, not Redmine TG Chat time formatting.
ActiveSupport.to_time_preserves_timezone = true if ActiveSupport.respond_to?(:to_time_preserves_timezone=)

if Rails.env.production? && !ENV['REDMINE_TG_CHAT_KEEPER_STARTED']
  ENV['REDMINE_TG_CHAT_KEEPER_STARTED'] = '1'
  Thread.new do
    sleep 60
    loop do
      begin
        Rails.application.executor.wrap do
          if RedmineTgChat::Configuration.proxy_rotation_enabled? &&
             TgChatProxyEntry.table_exists?
            active_count = TgChatProxyEntry.active_entries.count
            newest = TgChatProxyEntry.active_entries.maximum(:updated_at)
            stale = newest.blank? || newest < 15.minutes.ago
            if active_count < 3 || stale
              RedmineTgChat::ProxyRotator.new.find_working_proxy!(force_rotate: false)
            end
          end
        end
      rescue StandardError => e
        Rails.logger.warn("[redmine_tg_chat] proxy keeper check failed: #{RedmineTgChat::TelegramClient.safe_error_message(e)}")
      ensure
        sleep 900
      end
    end
  end
end
