module RedmineTgChat
  module Patches
    module AttachmentPatch
      extend ActiveSupport::Concern

      included do
        after_commit :tg_chat_enqueue_issue_attachment_sync, on: [:create, :update]
      end

      private

      def tg_chat_enqueue_issue_attachment_sync
        return if RedmineTgChat::SyncContext.suppressed?
        return unless container_type == 'Issue' && container_id.present?

        if respond_to?(:previously_new_record?) && !previously_new_record?
          container_changed = (respond_to?(:saved_change_to_container_id?) && saved_change_to_container_id?) ||
                              (respond_to?(:saved_change_to_container_type?) && saved_change_to_container_type?)
          return unless container_changed
        end

        has_journals = Journal.exists?(journalized_type: 'Issue', journalized_id: container_id)
        has_attachment_detail = defined?(JournalDetail) && JournalDetail.respond_to?(:exists?) &&
                                JournalDetail.exists?(property: 'attachment', prop_key: id.to_s)
        return if has_journals || has_attachment_detail

        issue = Issue.find_by(id: container_id)
        return unless issue&.project&.module_enabled?(:redmine_tg_chat)

        subscription = TgChatProjectSubscription.for_project(issue.project)
        return unless subscription&.enabled? && subscription.auto_create_topics?

        TgChatCreateTopicJob.perform_later(container_id)
      end
    end
  end
end
