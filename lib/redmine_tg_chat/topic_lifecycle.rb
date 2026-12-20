module RedmineTgChat
  module TopicLifecycle
    module_function

    def topic_missing_error?(error)
      return false unless error.is_a?(TelegramClient::ApiError)
      return false unless error.error_code.to_i == 400

      description = error.description.to_s.upcase
      description.include?('MESSAGE THREAD NOT FOUND') ||
        description.include?('TOPIC_DELETED') ||
        description.include?('TOPIC_ID_INVALID')
    end

    def topic_not_modified_error?(error)
      return false unless error.is_a?(TelegramClient::ApiError)
      return false unless error.error_code.to_i == 400

      description = error.description.to_s.upcase
      description.include?('TOPIC_NOT_MODIFIED') ||
        description.include?('TOPIC_CLOSED') ||
        description.include?('TOPIC_NOT_CLOSED')
    end

    def issue_closed?(issue)
      issue.respond_to?(:closed?) ? issue.closed? : false
    end

    def issue_closed_timestamp(issue, fallback: Time.current)
      issue.respond_to?(:closed_on) && issue.closed_on ? issue.closed_on : fallback
    end

    def sync_issue_closure_state(issue, topic: nil, client: nil)
      return unless issue

      topic ||= TgChatIssueTopic.find_by(issue_id: issue.id)
      return unless topic

      if issue_closed?(issue)
        closed_time = topic.closed_at || issue_closed_timestamp(issue)
        if topic.respond_to?(:closed_at) && topic.closed_at.nil?
          if topic.persisted?
            topic.update_columns(closed_at: closed_time, updated_at: Time.current)
          else
            topic.closed_at = closed_time
          end
        elsif !topic.respond_to?(:closed_at)
          nil
        end
        return if topic.respond_to?(:telegram_deleted_at) && topic.telegram_deleted_at.present?

        tg_client = client || TelegramClient.new
        begin
          tg_client.close_forum_topic(chat_id: topic.chat_id, message_thread_id: topic.message_thread_id)
        rescue TelegramClient::ApiError => e
          if topic_missing_error?(e)
            if topic.persisted?
              topic.update_columns(telegram_deleted_at: Time.current, conversation_active: false, updated_at: Time.current)
            end
          elsif !topic_not_modified_error?(e)
            Rails.logger.warn("[redmine_tg_chat] topic close failed for issue ##{issue.id} (#{e.error_code}): #{e.description}")
          end
        rescue StandardError => e
          Rails.logger.warn("[redmine_tg_chat] topic close failed for issue ##{issue.id}: #{TelegramClient.safe_error_message(e)}")
        end
      else
        return unless topic.respond_to?(:closed_at) && topic.closed_at.present?

        topic.update_columns(closed_at: nil, updated_at: Time.current) if topic.persisted?
        if topic.telegram_deleted_at.nil?
          tg_client = client || TelegramClient.new
          begin
            tg_client.reopen_forum_topic(chat_id: topic.chat_id, message_thread_id: topic.message_thread_id)
          rescue TelegramClient::ApiError => e
            unless topic_not_modified_error?(e)
              Rails.logger.warn("[redmine_tg_chat] topic reopen failed for issue ##{issue.id} (#{e.error_code}): #{e.description}")
            end
          rescue StandardError => e
            Rails.logger.warn("[redmine_tg_chat] topic reopen failed for issue ##{issue.id}: #{TelegramClient.safe_error_message(e)}")
          end
        end
      end
    end

    def reconcile_closed_issues!(client: nil, now: Time.current)
      return unless TgChatIssueTopic.table_exists?
      return unless TgChatIssueTopic.column_names.include?('closed_at')

      TgChatIssueTopic.where(closed_at: nil, telegram_deleted_at: nil).includes(:issue).find_each do |topic|
        issue = topic.issue
        sync_issue_closure_state(issue, topic: topic, client: client) if issue && issue_closed?(issue)
      end
    end

    def cleanup_expired_topics!(client: nil, now: Time.current)
      return 0 unless TgChatIssueTopic.table_exists?
      return 0 unless TgChatIssueTopic.column_names.include?('closed_at')

      reconcile_closed_issues!(client: client, now: now)
      days = Configuration.autodelete_closed_topics_days
      return 0 unless days

      cutoff = now - days.days
      deleted_count = 0
      tg_client = nil

      TgChatIssueTopic.where(telegram_deleted_at: nil).where.not(closed_at: nil)
                      .where('closed_at <= ?', cutoff).includes(:issue).find_each do |topic|
        if topic.issue && !issue_closed?(topic.issue)
          topic.update_columns(closed_at: nil, updated_at: now) if topic.persisted?
          next
        end

        tg_client ||= client || TelegramClient.new
        begin
          tg_client.delete_forum_topic(chat_id: topic.chat_id, message_thread_id: topic.message_thread_id)
          topic.update_columns(telegram_deleted_at: now, conversation_active: false, updated_at: now) if topic.persisted?
          deleted_count += 1
        rescue TelegramClient::ApiError => e
          if topic_missing_error?(e)
            topic.update_columns(telegram_deleted_at: now, conversation_active: false, updated_at: now) if topic.persisted?
            deleted_count += 1
          else
            Rails.logger.warn("[redmine_tg_chat] topic autodelete failed for issue ##{topic.issue_id} (#{e.error_code}): #{e.description}")
          end
        rescue StandardError => e
          Rails.logger.warn("[redmine_tg_chat] topic autodelete failed for issue ##{topic.issue_id}: #{TelegramClient.safe_error_message(e)}")
        end
      end

      deleted_count
    end
  end
end
