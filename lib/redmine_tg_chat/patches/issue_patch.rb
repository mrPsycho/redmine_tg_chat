module RedmineTgChat
  module Patches
    module IssuePatch
      extend ActiveSupport::Concern

      included do
        after_commit :tg_chat_enqueue_topic_creation, on: :create
      end

      private

      def tg_chat_enqueue_topic_creation
        return if RedmineTgChat::SyncContext.suppressed?
        return unless project&.module_enabled?(:redmine_tg_chat)

        subscription = TgChatProjectSubscription.for_project(project)
        return unless subscription&.enabled? && subscription.auto_create_topics?

        TgChatCreateTopicJob.perform_later(id)
      end
    end

  end
end
