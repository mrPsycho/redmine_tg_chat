module RedmineTgChat
  module Patches
    module UserPreferencePatch
      extend ActiveSupport::Concern

      included do
        if respond_to?(:safe_attributes)
          safe_attributes 'telegram_username'
        end
        after_save :tg_chat_sync_telegram_username
      end

      def telegram_username
        TgChatUserMapping.normalize_username(self[:telegram_username])
      end

      def telegram_username=(value)
        self[:telegram_username] = TgChatUserMapping.normalize_username(value)
      end

      private

      def tg_chat_sync_telegram_username
        TgChatUserMapping.sync_for_user(user, telegram_username)
      end
    end

  end
end
