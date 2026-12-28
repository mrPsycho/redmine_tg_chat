module RedmineTgChat
  module OutboundSync
    @sync_locks_mutex = Mutex.new
    @sync_locks = {}

    module_function

    def topic_autodeleted_for_closed_issue?(topic, issue)
      topic.respond_to?(:telegram_deleted_at) && topic.telegram_deleted_at.present? &&
        TopicLifecycle.issue_closed?(issue)
    end

    def originated_from_telegram_import?(issue)
      TgChatSyncedMessage.exists?(issue_id: issue.id, journal_id: nil,
                                  direction: 'telegram_to_redmine')
    end

    def delivered_outbound_message?(issue_id:, journal_id: nil, attachment_id: nil)
      clauses = ['issue_id = ?', 'direction = ?', 'telegram_message_id IS NOT NULL']
      binds = [issue_id, 'redmine_to_telegram']

      if journal_id.nil?
        clauses << 'journal_id IS NULL'
      else
        clauses << 'journal_id = ?'
        binds << journal_id
      end

      if attachment_id.nil?
        clauses << 'attachment_id IS NULL'
      else
        clauses << 'attachment_id = ?'
        binds << attachment_id
      end

      TgChatSyncedMessage.exists?([clauses.join(' AND '), *binds])
    end

    def attachment_delivered_outbound?(issue_id:, attachment_id:)
      return false unless issue_id && attachment_id

      TgChatSyncedMessage.exists?([
        'issue_id = ? AND direction = ? AND attachment_id = ? AND telegram_message_id IS NOT NULL',
        issue_id, 'redmine_to_telegram', attachment_id
      ]) || TgChatSyncedMessage.exists?(issue_id: issue_id,
                                        direction: 'telegram_to_redmine',
                                        attachment_id: attachment_id)
    end

    def with_sync_lock(key)
      lock = @sync_locks_mutex.synchronize do
        @sync_locks[key] ||= Mutex.new
      end
      lock.synchronize { yield }
    end

    def sync_new_issue(issue_id)
      with_sync_lock("issue:#{issue_id}") { sync_new_issue_locked(issue_id) }
    end

    def sync_new_issue_locked(issue_id)
      issue = Issue.find_by(id: issue_id)
      return unless issue

      subscription = TgChatProjectSubscription.for_project(issue.project)
      return unless subscription&.enabled? && subscription.auto_create_topics?
      return unless issue.project.module_enabled?(:redmine_tg_chat)

      client = TelegramClient.new
      topic = TgChatIssueTopic.find_by(issue_id: issue.id)
      return if topic && topic_autodeleted_for_closed_issue?(topic, issue)
      return if originated_from_telegram_import?(issue)

      if topic && topic.respond_to?(:telegram_deleted_at) && topic.telegram_deleted_at.present?
        topic = recreate_topic_for_deleted_topic(client, topic, subscription, issue)
        return unless topic
      end

      unless topic
        result = client.create_forum_topic(chat_id: subscription.chat_id,
                                           name: Formatter.topic_title(issue))
        thread_id = result['message_thread_id']
        return unless thread_id

        begin
          topic = TgChatIssueTopic.create!(issue: issue, project: issue.project,
                                           chat_id: subscription.chat_id,
                                           message_thread_id: thread_id,
                                           conversation_active: Configuration.default_conversation_active?)
        rescue ActiveRecord::RecordNotUnique
          topic = TgChatIssueTopic.find_by(issue_id: issue.id)
          return unless topic
        end
      end

      delivered = delivered_outbound_message?(issue_id: issue.id)
      sent = unless delivered
        send_message_with_sync_claim(
          sync_key: "out:issue:#{issue.id}",
          issue: issue, topic: topic, direction: 'redmine_to_telegram'
        ) do
          send_message_with_topic_recovery(client, topic, subscription, issue,
                                           Formatter.issue_message(issue))
        end
      end
      return unless delivered || sent

      issue.attachments.each do |attachment|
        journal_attachment = if defined?(JournalDetail) && JournalDetail.respond_to?(:table_exists?) && JournalDetail.table_exists?
                               JournalDetail.exists?(property: 'attachment', prop_key: attachment.id.to_s)
                             else
                               false
                             end
        send_attachment(client, topic, attachment) unless journal_attachment
      end

      if TopicLifecycle.issue_closed?(issue)
        TopicLifecycle.sync_issue_closure_state(issue, topic: topic, client: client)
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
    rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET,
           Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ETIMEDOUT, Errno::EPIPE,
           EOFError, SocketError, OpenSSL::SSL::SSLError, Net::HTTPFatalError,
           Net::HTTPClientException, Net::HTTPError, IOError,
           RedmineTgChat::Socks5HTTP::ProxyError,
           RedmineTgChat::TelegramClient::ApiError => e
      raise e
    rescue RuntimeError => e
      raise if e.message.to_s.include?('No working proxy')
      Rails.logger.error(
        "[redmine_tg_chat] unexpected outbound issue sync failure: " \
        "#{TelegramClient.safe_error_message(e)}"
      )
      nil
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def sync_journal(journal_id)
      with_sync_lock("journal:#{journal_id}") { sync_journal_locked(journal_id) }
    end

    def sync_journal_locked(journal_id)
      journal = Journal.find_by(id: journal_id)
      return unless journal
      return if SyncContext.suppressed? || journal.journalized_type != 'Issue'
      return unless journal.respond_to?(:issue)

      issue = journal.issue
      return unless issue

      subscription = TgChatProjectSubscription.for_project(issue.project)
      return unless subscription&.enabled? && subscription.replicate_journals?

      topic = TgChatIssueTopic.find_by(issue_id: issue.id)
      if topic && topic_autodeleted_for_closed_issue?(topic, issue)
        return
      end
      if topic && topic.respond_to?(:telegram_deleted_at) && topic.telegram_deleted_at.present?
        topic = recreate_topic_for_deleted_topic(TelegramClient.new, topic, subscription, issue)
        return unless topic
      end
      pending_initial = issue.is_a?(Issue) &&
                        TgChatSyncedMessage.exists?(sync_key: "out:issue:#{issue.id}",
                                                    telegram_message_id: nil)
      if (!topic || pending_initial) && subscription.auto_create_topics? && !TopicLifecycle.issue_closed?(issue)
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

      text = Formatter.journal_message(journal).to_s.strip
      text = "📎 Attachment added by #{journal.user&.name || 'Unknown'}" if text.blank? ||
        !text.match?(/[[:alnum:][:punct:]]/)
      delivered = delivered_outbound_message?(issue_id: issue.id, journal_id: journal.id)
      unless delivered
        send_message_with_sync_claim(
          sync_key: "out:journal:#{journal.id}",
          issue: issue, topic: topic, journal: journal,
          direction: 'redmine_to_telegram'
        ) do
          send_message_with_topic_recovery(client, topic, subscription, issue, text)
        end
      end

      if journal.respond_to?(:details)
        attachment_details = if journal.details.respond_to?(:where)
                               journal.details.where(property: 'attachment')
                             else
                               Array(journal.details).select { |detail| detail.property.to_s == 'attachment' }
                             end
        each_detail = attachment_details.respond_to?(:find_each) ? attachment_details.method(:find_each) : lambda { |&block| attachment_details.each(&block) }
        each_detail.call do |detail|
          if detail.respond_to?(:old_value) && detail.old_value.present? &&
             (!detail.respond_to?(:value) || detail.value.blank?)
            next
          end

          attachment = Attachment.find_by(id: detail.prop_key)
          if attachment
            delivered = attachment_delivered_outbound?(issue_id: issue.id, attachment_id: attachment.id)
            send_attachment(client, topic, attachment, journal: journal) unless delivered
          end
        end
      end

      TopicLifecycle.sync_issue_closure_state(
        issue,
        topic: TgChatIssueTopic.find_by(issue_id: issue.id) || topic,
        client: client
      )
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
    rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET,
           Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ETIMEDOUT, Errno::EPIPE,
           EOFError, SocketError, OpenSSL::SSL::SSLError, Net::HTTPFatalError,
           Net::HTTPClientException, Net::HTTPError, IOError,
           RedmineTgChat::Socks5HTTP::ProxyError,
           RedmineTgChat::TelegramClient::ApiError => e
      raise e
    rescue RuntimeError => e
      raise if e.message.to_s.include?('No working proxy')
      Rails.logger.warn("[redmine_tg_chat] unexpected outbound journal sync failure: #{TelegramClient.safe_error_message(e)}")
      nil
    end

    def topic_deleted_error?(error)
      return false unless error.is_a?(TelegramClient::ApiError)
      return false unless error.error_code.to_i == 400
      description = error.description.to_s.upcase
      description.include?('MESSAGE THREAD NOT FOUND') ||
        description.include?('TOPIC_DELETED') ||
        description.include?('TOPIC_ID_INVALID') ||
        description.include?('TOPIC_CLOSED')
    end

    def recreate_topic_for_deleted_topic(client, topic, subscription, issue)
      topic.destroy!
      result = client.create_forum_topic(chat_id: subscription.chat_id,
                                         name: Formatter.topic_title(issue))
      thread_id = result['message_thread_id']
      return nil unless thread_id
      TgChatIssueTopic.create!(issue: issue, project: issue.project,
                               chat_id: subscription.chat_id,
                               message_thread_id: thread_id,
                               conversation_active: Configuration.default_conversation_active?)
    rescue StandardError
      nil
    end

    def send_message_with_topic_recovery(client, topic, subscription, issue, text)
      text = text.to_s.strip
      text = '📎 Attachment added' if text.blank?
      client.send_message(chat_id: topic.chat_id, text: text,
                          message_thread_id: topic.message_thread_id)
    rescue TelegramClient::ApiError => e
      raise unless topic_deleted_error?(e)
      if e.description.to_s.upcase.include?('TOPIC_CLOSED')
        begin
          client.reopen_forum_topic(chat_id: topic.chat_id,
                                    message_thread_id: topic.message_thread_id)
          return client.send_message(chat_id: topic.chat_id, text: text,
                                     message_thread_id: topic.message_thread_id)
        rescue NoMethodError, StandardError
        end
      end
      fresh_topic = recreate_topic_for_deleted_topic(client, topic, subscription, issue)
      raise unless fresh_topic
      topic = fresh_topic
      client.send_message(chat_id: topic.chat_id, text: text,
                          message_thread_id: topic.message_thread_id)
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
      with_sync_lock("attachment:#{attachment.id}") do
        return if attachment_delivered_outbound?(issue_id: topic.issue.id,
                                                 attachment_id: attachment.id)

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
      send_message_with_sync_claim(
        sync_key: "out:att:#{attachment.id}",
        issue: topic.issue, topic: topic, journal: journal,
        attachment: attachment, direction: 'redmine_to_telegram'
      ) do
        if attachment.image? && attachment.filesize.to_i < 10 * 1024 * 1024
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
      end
      end
    rescue TelegramClient::ApiError => e
      if e.error_code.to_i == 400 &&
         e.description.to_s.include?('file must be non-empty')
        raise TelegramClient::ApiError.new(400, e.description, retryable: true)
      end
      if topic_deleted_error?(e)
        subscription = TgChatProjectSubscription.for_project(topic.issue.project)
        fresh_topic = recreate_topic_for_deleted_topic(client, topic, subscription, topic.issue) if subscription
        return send_attachment(client, fresh_topic, attachment, journal: journal) if fresh_topic
      end
      raise if e.retryable?
      Rails.logger.warn("[redmine_tg_chat] attachment sync failed for attachment #{attachment&.id} (#{e.error_code}): #{e.description}")
      nil
    end

    def claim_sync_row(sync_key:, issue:, topic:, direction:, journal: nil, attachment: nil)
      row = TgChatSyncedMessage.find_by(sync_key: sync_key)
      unless row
        begin
          row = TgChatSyncedMessage.create!(
            issue: issue,
            journal: journal,
            attachment: attachment,
            chat_id: topic.chat_id,
            message_thread_id: topic.message_thread_id,
            telegram_message_id: nil,
            direction: direction,
            sync_key: sync_key
          )
          return [true, row]
        rescue ActiveRecord::RecordNotUnique
          row = TgChatSyncedMessage.find_by(sync_key: sync_key)
        end
      end
      return [false, row] unless row

      if row.telegram_message_id.present?
        [false, row]
      elsif row.updated_at > 2.minutes.ago
        [false, row]
      else
        row.with_lock do
          row.reload
          if row.telegram_message_id.present?
            next [false, row]
          elsif row.updated_at > 2.minutes.ago
            next [false, row]
          else
            row.update_columns(message_thread_id: topic.message_thread_id, updated_at: Time.current)
            next [true, row]
          end
        end
      end
    rescue ActiveRecord::RecordNotUnique
      [false, nil]
    end

    def send_message_with_sync_claim(sync_key:, issue:, topic:, direction:, journal: nil, attachment: nil)
      unless issue.is_a?(Issue)
        sent = yield
        return sent
      end
      claimed, row = claim_sync_row(sync_key: sync_key, issue: issue, topic: topic,
                                    direction: direction, journal: journal, attachment: attachment)
      return nil unless claimed

      begin
        sent = yield
      rescue StandardError
        row.destroy! if row.persisted? && row.telegram_message_id.nil?
        raise
      end
      return nil unless sent
      message_id = sent['message_id'] || sent[:message_id]
      return nil unless message_id
      current_thread_id = TgChatIssueTopic.where(issue_id: issue.id).pick(:message_thread_id) || topic.message_thread_id
      row.update!(telegram_message_id: message_id, message_thread_id: current_thread_id)
      sent
    end

    def retry_unsynced!(since: 7.days.ago, grace_period: 60.seconds, limit: 50)
      delivered = 0
      grace_period = [grace_period.to_f, 0.0].max
      latest = Time.current - grace_period
      TgChatProjectSubscription.where(enabled: true).find_each do |subscription|
        break if delivered >= limit
        project = subscription.project
        next unless project&.module_enabled?(:redmine_tg_chat)
        cutoff = [subscription.created_at, since].compact.max

        Issue.where(project_id: project.id)
             .where('created_on >= ? AND created_on <= ?', cutoff, latest)
             .find_each do |issue|
          break if delivered >= limit
          base_key = "out:issue:#{issue.id}"
          base_row = TgChatSyncedMessage.find_by(sync_key: base_key)
          synced = base_row && (base_row.telegram_message_id.present? ||
            (base_row.telegram_message_id.nil? && base_row.updated_at > 2.minutes.ago))
          unless synced
            next if originated_from_telegram_import?(issue)
            if (topic = TgChatIssueTopic.find_by(issue_id: issue.id)) && topic_autodeleted_for_closed_issue?(topic, issue)
              next
            end
            before_count = TgChatSyncedMessage.where(issue_id: issue.id, direction: 'redmine_to_telegram')
                                              .where.not(telegram_message_id: nil).count
            begin
              sync_new_issue(issue.id)
            rescue StandardError => e
              Rails.logger.warn("[redmine_tg_chat] catch-up issue ##{issue.id} failed: #{TelegramClient.safe_error_message(e)}")
            end
            after_count = TgChatSyncedMessage.where(issue_id: issue.id, direction: 'redmine_to_telegram')
                                             .where.not(telegram_message_id: nil).count
            delivered += 1 if after_count > before_count
          else
            if Attachment.column_names.include?('created_on')
              unsynced_initial = issue.attachments.any? do |attachment|
                created_ok = attachment.respond_to?(:created_on) && attachment.created_on ? attachment.created_on <= latest : true
                journaled = defined?(JournalDetail) && JournalDetail.respond_to?(:table_exists?) &&
                            JournalDetail.table_exists? &&
                            JournalDetail.exists?(property: 'attachment', prop_key: attachment.id.to_s)
                created_ok && !journaled && !attachment_delivered_outbound?(issue_id: issue.id,
                                                                               attachment_id: attachment.id)
              end
              if unsynced_initial
                before_count = TgChatSyncedMessage.where(issue_id: issue.id, direction: 'redmine_to_telegram')
                                                  .where.not(telegram_message_id: nil).count
                begin
                  sync_new_issue(issue.id)
                rescue StandardError => e
                  Rails.logger.warn("[redmine_tg_chat] catch-up issue attachment ##{issue.id} failed: #{TelegramClient.safe_error_message(e)}")
                end
                after_count = TgChatSyncedMessage.where(issue_id: issue.id, direction: 'redmine_to_telegram')
                                                 .where.not(telegram_message_id: nil).count
                delivered += 1 if after_count > before_count
              end
            end
          end
        end

        TgChatSyncedMessage.where(direction: 'redmine_to_telegram', journal_id: nil,
                                  attachment_id: nil, telegram_message_id: nil)
                           .where('updated_at <= ?', 2.minutes.ago)
                           .includes(:issue)
                           .find_each do |stale_row|
          break if delivered >= limit
          issue = stale_row.issue
          next unless issue&.project_id == project.id
          if (topic = TgChatIssueTopic.find_by(issue_id: issue.id)) && topic_autodeleted_for_closed_issue?(topic, issue)
            next
          end
          before_count = TgChatSyncedMessage.where(issue_id: issue.id, direction: 'redmine_to_telegram')
                                            .where.not(telegram_message_id: nil).count
          begin
            sync_new_issue(issue.id)
          rescue StandardError => e
            Rails.logger.warn("[redmine_tg_chat] catch-up issue ##{issue.id} failed: #{TelegramClient.safe_error_message(e)}")
          end
          after_count = TgChatSyncedMessage.where(issue_id: issue.id, direction: 'redmine_to_telegram')
                                           .where.not(telegram_message_id: nil).count
          delivered += 1 if after_count > before_count
        end

        Journal.where(journalized_type: 'Issue', created_on: cutoff..latest)
               .includes(:issue).order(created_on: :asc, id: :asc).find_each do |journal|
          break if delivered >= limit
          issue = journal.issue
          next unless issue&.project_id == project.id
          next if TgChatSyncedMessage.exists?(journal_id: journal.id,
                                               direction: 'telegram_to_redmine')
          if (topic = TgChatIssueTopic.find_by(issue_id: issue.id)) && topic_autodeleted_for_closed_issue?(topic, issue)
            next
          end
          journal_key = "out:journal:#{journal.id}"
          journal_row = TgChatSyncedMessage.find_by(sync_key: journal_key)
          journal_synced = journal_row && (journal_row.telegram_message_id.present? ||
            (journal_row.telegram_message_id.nil? && journal_row.updated_at > 2.minutes.ago))
          if journal_synced
            unsynced_attachment = if journal.respond_to?(:details)
                                    journal.details.where(property: 'attachment').any? do |detail|
                                      next false unless detail.value.present?
                                      attachment = Attachment.find_by(id: detail.prop_key)
                                      next false unless attachment
                                      created_ok = if Attachment.column_names.include?('created_on') && attachment.respond_to?(:created_on)
                                                     attachment.created_on.nil? || attachment.created_on <= latest
                                                   else
                                                     true
                                                   end
                                      created_ok && !attachment_delivered_outbound?(issue_id: issue.id,
                                                                                    attachment_id: attachment.id)
                                    end
                                  else
                                    false
                                  end
            unless unsynced_attachment
              next
            end
          end
          before_count = TgChatSyncedMessage.where(journal_id: journal.id,
                                                   direction: 'redmine_to_telegram')
                                            .where.not(telegram_message_id: nil).count
          begin
            sync_journal(journal.id)
          rescue StandardError => e
            Rails.logger.warn("[redmine_tg_chat] catch-up journal ##{journal.id} failed: #{TelegramClient.safe_error_message(e)}")
          end
          after_count = TgChatSyncedMessage.where(journal_id: journal.id,
                                                  direction: 'redmine_to_telegram')
                                           .where.not(telegram_message_id: nil).count
          delivered += 1 if after_count > before_count
        end
      end
      delivered
    rescue StandardError => e
      Rails.logger.warn("[redmine_tg_chat] retry_unsynced! failed: #{TelegramClient.safe_error_message(e)}")
      delivered
    end
  end
end
