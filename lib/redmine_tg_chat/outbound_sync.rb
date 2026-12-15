module RedmineTgChat
  module OutboundSync
    module_function

    def sync_new_issue(issue_id)
      issue = Issue.find_by(id: issue_id)
      return unless issue

      subscription = TgChatProjectSubscription.for_project(issue.project)
      return unless subscription&.enabled? && subscription.auto_create_topics?
      return unless issue.project.module_enabled?(:redmine_tg_chat)

      client = TelegramClient.new
      topic = TgChatIssueTopic.find_by(issue_id: issue.id)
      unless topic
        result = client.create_forum_topic(chat_id: subscription.chat_id,
                                           name: Formatter.topic_title(issue))
        thread_id = result['message_thread_id']
        return unless thread_id

        topic = TgChatIssueTopic.create!(issue: issue, project: issue.project,
                                         chat_id: subscription.chat_id,
                                         message_thread_id: thread_id,
                                         conversation_active: Configuration.default_conversation_active?)
      end

      unless TgChatSyncedMessage.exists?(issue_id: issue.id, journal_id: nil,
                                         attachment_id: nil,
                                         direction: 'redmine_to_telegram')
        sent = client.send_message(chat_id: topic.chat_id,
                                   text: Formatter.issue_message(issue),
                                   message_thread_id: topic.message_thread_id)
        record_message(issue: issue, topic: topic, direction: 'redmine_to_telegram',
                       telegram_message_id: sent['message_id'])
      end

      issue.attachments.each do |attachment|
        send_attachment(client, topic, attachment)
      end
      nil
    rescue TelegramClient::ApiError => e
      if e.error_code.to_i == 400 &&
         e.description.to_s.include?('file must be non-empty')
        raise TelegramClient::ApiError.new(400, e.description, retryable: true)
      end
      raise if e.retryable?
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
      raise if e.is_a?(Net::OpenTimeout) || e.is_a?(Net::ReadTimeout) ||
               e.is_a?(Errno::ECONNREFUSED) || e.is_a?(Errno::ECONNRESET) ||
               e.is_a?(RedmineTgChat::Socks5HTTP::ProxyError)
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
      if !topic && subscription.auto_create_topics?
        sync_new_issue(issue.id)
        topic = TgChatIssueTopic.find_by(issue_id: issue.id)
      end
      return unless topic

      client = TelegramClient.new

      if topic_name_changed?(journal)
        begin
          client.edit_forum_topic(chat_id: topic.chat_id,
                                  message_thread_id: topic.message_thread_id,
                                  name: Formatter.topic_title(issue))
        rescue TelegramClient::ApiError => e
          if !(e.error_code.to_i == 400 && e.description.to_s.upcase.include?('TOPIC_NOT_MODIFIED'))
            Rails.logger.warn("[redmine_tg_chat] topic rename failed (#{e.error_code}): #{e.description}")
          end
        rescue StandardError => e
          Rails.logger.warn("[redmine_tg_chat] topic rename failed: #{TelegramClient.safe_error_message(e)}")
        end
      end

      unless TgChatSyncedMessage.exists?(issue_id: issue.id, journal_id: journal.id,
                                         direction: 'redmine_to_telegram')
        sent = client.send_message(chat_id: topic.chat_id,
                                   text: Formatter.journal_message(journal),
                                   message_thread_id: topic.message_thread_id)
        record_message(issue: issue, topic: topic, journal: journal,
                       direction: 'redmine_to_telegram',
                       telegram_message_id: sent['message_id'])
      end

      if journal.respond_to?(:details)
        attachment_details = if journal.details.respond_to?(:where)
                               journal.details.where(property: 'attachment')
                             else
                               Array(journal.details).select { |detail| detail.property.to_s == 'attachment' }
                             end
        each_detail = attachment_details.respond_to?(:find_each) ? attachment_details.method(:find_each) : lambda { |&block| attachment_details.each(&block) }
        each_detail.call do |detail|
          attachment = Attachment.find_by(id: detail.prop_key)
          if attachment
            delivered = TgChatSyncedMessage.exists?(issue_id: issue.id, journal_id: journal.id,
                                                    attachment_id: attachment.id,
                                                    direction: 'redmine_to_telegram')
            send_attachment(client, topic, attachment, journal: journal) unless delivered
          end
        end
      end
    rescue TelegramClient::ApiError => e
      if e.error_code.to_i == 400 &&
         e.description.to_s.include?('file must be non-empty')
        raise TelegramClient::ApiError.new(400, e.description, retryable: true)
      end
      raise if e.retryable?
      Rails.logger.warn("[redmine_tg_chat] outbound journal sync failed (#{e.error_code}): #{e.description}")
      nil
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def topic_name_changed?(journal)
      return false unless journal.respond_to?(:details)

      details = journal.details
      if details.respond_to?(:where)
        attr_details = details.where(property: 'attr')
        if attr_details.respond_to?(:to_a)
          details = attr_details.to_a
        elsif attr_details.respond_to?(:find_each)
          found = []
          attr_details.find_each { |detail| found << detail }
          details = found
        end
      elsif details.respond_to?(:to_a)
        details = details.to_a
      end

      Array(details).any? do |detail|
        detail.property.to_s == 'attr' && %w[subject project_id].include?(detail.prop_key.to_s)
      end
    end
    module_function :topic_name_changed?

    def send_attachment(client, topic, attachment, journal: nil)
      path = attachment.diskfile
      return unless path && File.file?(path)
      disk_size = begin
        File.size(path)
      rescue StandardError
        attachment.filesize.to_i
      end
      if disk_size.zero?
        Rails.logger.warn(
          "[redmine_tg_chat] skipped zero-byte attachment #{attachment&.id} for issue #{topic.issue.id}"
        )
        return
      end
      delivered = TgChatSyncedMessage.exists?(issue_id: topic.issue.id, journal_id: journal&.id,
                                              attachment_id: attachment.id,
                                              direction: 'redmine_to_telegram')
      return if delivered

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
      if e.error_code.to_i == 400 &&
         e.description.to_s.include?('file must be non-empty')
        raise TelegramClient::ApiError.new(400, e.description, retryable: true)
      end
      raise if e.retryable?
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
