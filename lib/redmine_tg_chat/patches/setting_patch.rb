module RedmineTgChat
  module Patches
    module SettingPatch
      extend ActiveSupport::Concern

      included do
        before_save :tg_chat_encrypt_plugin_secrets
      end

      private

      def tg_chat_encrypt_plugin_secrets
        return unless name == 'plugin_redmine_tg_chat'

        settings = normalize_settings(value)
        existing = normalize_settings(self.class.find_by(name: 'plugin_redmine_tg_chat')&.value)

        encrypt_setting_secret(settings, existing, 'bot_token', 'bot_token_encrypted', 'clear_bot_token')
        encrypt_setting_secret(settings, existing, 'webhook_secret', 'webhook_secret_encrypted', 'clear_webhook_secret')
        settings.delete('clear_proxy_url')
        settings.delete('proxy_url_encrypted')

        settings.delete('bot_token')
        settings.delete('clear_bot_token')
        settings.delete('webhook_secret')
        settings.delete('clear_webhook_secret')

        self.value = settings
      end

      def encrypt_setting_secret(settings, existing, plaintext_key, encrypted_key, clear_key)
        plaintext = settings[plaintext_key].presence
        clear = settings[clear_key].to_s == '1'

        if clear
          settings[encrypted_key] = ''
        elsif plaintext
          settings[encrypted_key] = RedmineTgChat::SecretStore.encrypt(plaintext)
        elsif settings.key?(encrypted_key) && settings[encrypted_key].present?
          settings[encrypted_key] = settings[encrypted_key]
        else
          settings[encrypted_key] = existing[encrypted_key].to_s
        end
      end

      def normalize_settings(raw_settings)
        return {} if raw_settings.blank?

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
    end
  end
end
