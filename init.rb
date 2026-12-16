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
    'proxy_list_urls' => "https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/socks5.txt\nhttps://raw.githubusercontent.com/monosans/proxy-list/main/proxies/http.txt\nhttps://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/protocols/socks5/data.txt\nhttps://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/protocols/http/data.txt\nhttps://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/socks5.txt\nhttps://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/http.txt",
    'proxy_probe_timeout' => '4',
    'proxy_max_candidates_per_scan' => '40',
    'default_conversation_active' => '0',
    'receive_mode' => 'polling'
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

Rails.application.config.after_initialize do
  RedmineTgChat.ensure_proxy_keeper_started
  RedmineTgChat.ensure_background_poller_started
end

ActiveSupport.on_load(:action_controller) do
  after_action do
    RedmineTgChat.ensure_proxy_keeper_started
    RedmineTgChat.ensure_background_poller_started
  end
end
