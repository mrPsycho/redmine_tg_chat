module RedmineTgChat
  module Patches
    module JournalPatch
      extend ActiveSupport::Concern

      included do
        after_commit :tg_chat_enqueue_journal_sync, on: :create
      end

      private

      def tg_chat_enqueue_journal_sync
        return if RedmineTgChat::SyncContext.suppressed?
        return if respond_to?(:private_notes?) && private_notes?
        return unless journalized_type == 'Issue'

        TgChatSyncJournalJob.perform_later(id)
      end
    end

  end
end
