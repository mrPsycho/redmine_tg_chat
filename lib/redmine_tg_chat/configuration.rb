require 'securerandom'

module RedmineTgChat
  module Configuration
    DEFAULT_PROXY_LIST_URLS = <<~PROXY_URLS.freeze
      https://raw.githubusercontent.com/hookzof/socks5_list/master/proxy.txt
    PROXY_URLS

    LEGACY_PROXY_LIST_URLS = [
      'https://raw.githubusercontent.com/iplocate/free-proxy-list/main/protocols/socks5.txt',
      'https://raw.githubusercontent.com/iplocate/free-proxy-list/main/all-proxies.txt',
      'https://raw.githubusercontent.com/iplocate/free-proxy-list/refs/heads/main/all-proxies.txt'
    ].freeze

    OLD_DEFAULT_PROXY_LIST_URLS = [
      'https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/socks5.txt',
      'https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/protocols/socks5/data.txt',
      'https://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/socks5.txt'
    ].freeze

    module_function

    def settings
      raw_settings = Setting.plugin_redmine_tg_chat || {}
      hash = if raw_settings.respond_to?(:to_unsafe_h)
               raw_settings.to_unsafe_h
             elsif raw_settings.respond_to?(:to_h)
               raw_settings.to_h
             else
               {}
             end

      hash.each_with_object({}) do |(key, value), normalized|
        normalized[key.to_s] = value
      end
    end

    def setting(key)
      settings[key.to_s]
    end

    def bot_token
      SecretStore.decrypt(setting(:bot_token_encrypted))
    end

    def bot_username
      setting(:bot_username).to_s.strip.sub(/\A@+/, '')
    end

    def update_bot_username!(username)
      normalized = username.to_s.strip.sub(/\A@+/, '')
      return bot_username if normalized.blank?
      return bot_username if bot_username.casecmp?(normalized)

      persist_settings('bot_username' => normalized)
      normalized
    end

    def sync_bot_username!(client = TelegramClient.new)
      me = client.get_me
      username = me['username'] || me[:username]
      update_bot_username!(username)
    rescue TelegramClient::ApiError, StandardError
      nil
    end

    def bot_token_configured?
      bot_token.present?
    end

    def receive_mode
      mode = setting(:receive_mode).to_s.strip.downcase
      %w[polling webhook].include?(mode) ? mode : 'polling'
    end

    def polling_enabled?
      receive_mode == 'polling'
    end

    def api_base_url
      configured = setting(:api_base_url).to_s.strip
      configured.present? ? configured.sub(%r{/+\z}, '') : 'https://api.telegram.org'
    end

    def autodelete_closed_topics_days
      raw = setting(:autodelete_closed_topics_days).to_s.strip
      value = Integer(raw, exception: false)
      return nil if value.nil? || value <= 0

      [value, 3650].min
    end

    def autodelete_closed_topics_enabled?
      !autodelete_closed_topics_days.nil?
    end

    def proxy_url
      unless proxy_rotation_enabled?
        return setting(:proxy_url).to_s.presence
      end
      if defined?(TgChatProxyEntry) && TgChatProxyEntry.table_exists?
        return TgChatProxyEntry.active_entry&.proxy_url
      end
      setting(:proxy_url).to_s.presence
    end

    def proxy_configured?
      proxy_url.present?
    end

    def active_proxy_url
      if proxy_rotation_enabled?
        if defined?(TgChatProxyEntry) && TgChatProxyEntry.table_exists?
          return TgChatProxyEntry.active_entry&.proxy_url
        end
        return nil
      end
      if defined?(TgChatProxyEntry) && TgChatProxyEntry.table_exists?
        entry_url = TgChatProxyEntry.active_entry&.proxy_url
        return entry_url if entry_url.present?
      end
      setting(:proxy_url).to_s.presence
    end

    def proxy_rotation_enabled?
      ActiveModel::Type::Boolean.new.cast(setting(:proxy_rotation_enabled))
    end

    def proxy_list_urls
      configured = setting(:proxy_list_urls).to_s
      configured_lines = configured.lines.map(&:strip).reject(&:blank?).uniq
      legacy_default = configured_lines.empty? ||
                       (configured_lines.length <= 3 &&
                        configured_lines.all? { |url| OLD_DEFAULT_PROXY_LIST_URLS.include?(url) }) ||
                       LEGACY_PROXY_LIST_URLS.any? { |url| configured.include?(url) }
      source = legacy_default ? DEFAULT_PROXY_LIST_URLS : configured
      source.lines.map(&:strip).reject(&:blank?).uniq
    end

    def proxy_probe_timeout
      value = clamped_integer(setting(:proxy_probe_timeout), 2, 30, 3)
      value == 2 ? 3 : value
    end

    def proxy_max_candidates_per_scan
      value = clamped_integer(setting(:proxy_max_candidates_per_scan), 5, 200, 40)
      value == 15 ? 40 : value
    end

    def masked_proxy_url
      RedmineTgChat::Socks5HTTP.masked_proxy_url(active_proxy_url)
    rescue ArgumentError, NameError
      nil
    end

    def webhook_secret
      SecretStore.decrypt(setting(:webhook_secret_encrypted))
    end

    def ensure_webhook_secret!
      secret = webhook_secret
      return secret if secret.present?

      secret = SecureRandom.hex(32)
      persist_settings('webhook_secret_encrypted' => SecretStore.encrypt(secret))
      secret
    end

    def save_secrets!(bot_token:, webhook_secret:)
      updates = {}

      if bot_token.present?
        updates['bot_token_encrypted'] = SecretStore.encrypt(bot_token)
      end

      if webhook_secret.present?
        updates['webhook_secret_encrypted'] = SecretStore.encrypt(webhook_secret)
      end

      persist_settings(updates) unless updates.empty?
    end

    def fallback_bot_user
      fallback_id = setting(:fallback_user_id).to_s
      fallback = User.find_by(id: fallback_id) if fallback_id.present?
      fallback || User.find_by(login: 'telegram_bot') || User.anonymous
    end

    def ensure_fallback_bot_user!
      user = User.find_by(login: 'telegram_bot')

      if user
        if user.status != User::STATUS_ACTIVE
          user.status = User::STATUS_ACTIVE
          user.save!
        end
      else
        host_name = Setting.host_name.to_s.split(':').first
        host_name = 'localhost' if host_name.blank?

        user = User.new(
          login: 'telegram_bot',
          firstname: 'Telegram',
          lastname: 'Bot',
          mail: "telegram_bot@#{host_name}",
          language: 'en',
          status: User::STATUS_ACTIVE
        )
        password = SecureRandom.hex(32)
        user.password = password
        user.password_confirmation = password
        user.save!
      end

      persist_settings('fallback_user_id' => user.id.to_s)
      user
    end

    def default_conversation_active?
      ActiveModel::Type::Boolean.new.cast(setting(:default_conversation_active)) == true
    end

    def webhook_url
      setting(:webhook_url).to_s
    end

    def effective_webhook_url
      configured = webhook_url
      return configured if configured.present?

      protocol = Setting.protocol.to_s.presence || 'http'
      host_name = Setting.host_name.to_s
      "#{protocol}://#{host_name}/redmine_tg_chat/webhook"
    end

    def clamped_integer(value, minimum, maximum, default)
      integer = Integer(value.to_s, exception: false)
      integer ? [[integer, minimum].max, maximum].min : default
    rescue ArgumentError
      default
    end
    private_class_method :clamped_integer

    def persist_settings(updates)
      normalized_updates = updates.each_with_object({}) do |(key, value), normalized|
        normalized[key.to_s] = value
      end
      Setting.plugin_redmine_tg_chat = settings.merge(normalized_updates)
    end
    private_class_method :persist_settings
  end
end
