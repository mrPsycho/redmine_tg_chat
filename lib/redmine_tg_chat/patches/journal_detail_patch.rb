module RedmineTgChat
  module Patches
    module JournalDetailPatch
      extend ActiveSupport::Concern

      included do
        after_commit :tg_chat_enqueue_attachment_detail_sync, on: :create
      end

      private

      def tg_chat_enqueue_attachment_detail_sync
        return if RedmineTgChat::SyncContext.suppressed?
        return unless property.to_s == 'attachment' && value.present? && journal_id.present?

        target_journal = if respond_to?(:association)
                           association(:journal).loaded? ? journal : nil
                         end
        target_journal ||= Journal.find_by(id: journal_id)
        return unless target_journal && target_journal.journalized_type == 'Issue'

        TgChatSyncJournalJob.perform_later(target_journal.id)
      end
    end
  end
end
