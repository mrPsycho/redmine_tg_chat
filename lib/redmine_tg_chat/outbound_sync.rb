module RedmineTgChat
  module OutboundSync
    module_function

    def sync_new_issue(issue_id)
      issue = Issue.find_by(id: issue_id)
      return unless issue

      subscription = TgChatProjectSubscription.for_project(issue.project)
      return unless subscription&.enabled? && subscription.auto_create_topics?
      return unless issue.project.module_enabled?(:redmine_tg_chat)
      return if TgChatIssueTopic.exists?(issue_id: issue.id)

      client = TelegramClient.new
      result = client.create_forum_topic(chat_id: subscription.chat_id,
                                         name: Formatter.topic_title(issue))
      thread_id = result['message_thread_id']
      return unless thread_id

      topic = TgChatIssueTopic.create!(issue: issue, project: issue.project,
                                       chat_id: subscription.chat_id,
                                       message_thread_id: thread_id,
                                       conversation_active: Configuration.default_conversation_active?)

      sent = client.send_message(chat_id: subscription.chat_id,
                                 text: Formatter.issue_message(issue),
                                 message_thread_id: thread_id)
      record_message(issue: issue, topic: topic, direction: 'redmine_to_telegram',
                     telegram_message_id: sent['message_id'])

      issue.attachments.each do |attachment|
        send_attachment(client, topic, attachment)
      end
    rescue TelegramClient::ApiError => e
      if e.error_code.to_i == 400 && e.description.to_s.include?('not enough rights')
        Rails.logger.error(
          "[redmine_tg_chat] outbound issue sync failed (#{e.error_code}): " \
          "Telegram denied createForumTopic. Ensure the bot is an administrator in the forum " \
          "supergroup and that 'Manage Topics' is enabled. #{e.description}"
        )
      else
        Rails.logger.warn("[redmine_tg_chat] outbound issue sync failed (#{e.error_code}): #{e.description}")
      end
      nil
    rescue StandardError => e
      Rails.logger.error(
        "[redmine_tg_chat] unexpected outbound issue sync failure: " \
        "#{TelegramClient.safe_error_message(e)}"
      )
      nil
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def sync_journal(journal_id)
      journal = Journal.find_by(id: journal_id)
      return unless journal
      return if SyncContext.suppressed? || journal.private_notes? || journal.journalized_type != 'Issue'

      issue = journal.issue
      return unless issue

      subscription = TgChatProjectSubscription.for_project(issue.project)
      return unless subscription&.enabled? && subscription.replicate_journals?

      topic = TgChatIssueTopic.find_by(issue_id: issue.id)
      return unless topic
      return if TgChatSyncedMessage.exists?(issue_id: issue.id, journal_id: journal.id,
                                            direction: 'redmine_to_telegram')

      client = TelegramClient.new
      sent = client.send_message(chat_id: topic.chat_id,
                                 text: Formatter.journal_message(journal),
                                 message_thread_id: topic.message_thread_id)
      record_message(issue: issue, topic: topic, journal: journal,
                     direction: 'redmine_to_telegram',
                     telegram_message_id: sent['message_id'])

      journal.details.where(property: 'attachment').find_each do |detail|
        attachment = Attachment.find_by(id: detail.prop_key)
        send_attachment(client, topic, attachment, journal: journal) if attachment
      end
    rescue TelegramClient::ApiError => e
      Rails.logger.warn("[redmine_tg_chat] outbound journal sync failed (#{e.error_code}): #{e.description}")
      nil
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def send_attachment(client, topic, attachment, journal: nil)
      path = attachment.diskfile
      return unless path && File.file?(path)

      result = if attachment.image? && attachment.filesize.to_i < 10 * 1024 * 1024
                 client.send_photo(chat_id: topic.chat_id, file_path: path,
                                   filename: attachment.filename,
                                   content_type: attachment.content_type.presence || 'image/jpeg',
                                   message_thread_id: topic.message_thread_id)
               else
                 client.send_document(chat_id: topic.chat_id, file_path: path,
                                      filename: attachment.filename,
                                      content_type: attachment.content_type.presence || 'application/octet-stream',
                                      message_thread_id: topic.message_thread_id)
               end
      record_message(issue: topic.issue, topic: topic, journal: journal,
                     attachment: attachment, direction: 'redmine_to_telegram',
                     telegram_message_id: result['message_id'])
    rescue TelegramClient::ApiError => e
      Rails.logger.warn("[redmine_tg_chat] attachment sync failed for attachment #{attachment&.id} (#{e.error_code}): #{e.description}")
      nil
    end

    def record_message(issue:, topic:, direction:, telegram_message_id:, journal: nil, attachment: nil)
      return unless telegram_message_id

      TgChatSyncedMessage.create(
        issue: issue,
        journal: journal,
        attachment: attachment,
        chat_id: topic.chat_id,
        message_thread_id: topic.message_thread_id,
        telegram_message_id: telegram_message_id,
        direction: direction
      )
    end
  end
end
