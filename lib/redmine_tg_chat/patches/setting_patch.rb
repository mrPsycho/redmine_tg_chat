module RedmineTgChat
  module Patches
    module SettingPatch
      extend ActiveSupport::Concern

      included do
        before_save :tg_chat_encrypt_plugin_secrets
      end

      private

      def tg_chat_encrypt_plugin_secrets
        return unless name == 'plugin_redmine_tg_chat' && value.is_a?(Hash)

        settings = value.deep_dup
        existing = self.class.find_by(name: 'plugin_redmine_tg_chat')&.value
        existing = existing.is_a?(Hash) ? existing : {}

        encrypt_setting_secret(settings, existing, 'bot_token', 'bot_token_encrypted', 'clear_bot_token')
        encrypt_setting_secret(settings, existing, 'webhook_secret', 'webhook_secret_encrypted', 'clear_webhook_secret')

        settings.delete('bot_token')
        settings.delete('clear_bot_token')
        settings.delete('webhook_secret')
        settings.delete('clear_webhook_secret')

        self.value = settings
      end

      def encrypt_setting_secret(settings, existing, plaintext_key, encrypted_key, clear_key)
        plaintext = setting_value(settings, plaintext_key).presence
        clear = setting_value(settings, clear_key).to_s == '1'

        if clear
          settings[encrypted_key] = ''
        elsif plaintext
          settings[encrypted_key] = RedmineTgChat::SecretStore.encrypt(plaintext)
        elsif setting_value(settings, encrypted_key).blank?
          previous = setting_value(existing, encrypted_key)
          settings[encrypted_key] = previous if previous.present?
        end
      end

      def setting_value(hash, key)
        hash[key.to_s] || hash[key.to_sym]
      end
    end
  end
end
