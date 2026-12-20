require 'json'
require 'time'

module RedmineTgChat
  module HistoryImporter
    module_function

    def parse_time(msg)
      if msg['date_unixtime'].present?
        Time.at(msg['date_unixtime'].to_i)
      elsif msg[:date_unixtime].present?
        Time.at(msg[:date_unixtime].to_i)
      elsif msg['date'].present? || msg[:date].present?
        Time.parse((msg['date'] || msg[:date]).to_s)
      else
        nil
      end
    rescue ArgumentError, TypeError
      nil
    end

    def flatten_text(text)
      return '' unless text
      return text.map { |el| el.is_a?(Hash) ? el['text'].to_s : el.to_s }.join if text.is_a?(Array)

      text.to_s
    end

    def format_rich_message_text(msg)
      parts = []
      base = flatten_text(msg['text']).strip
      parts << base if base.present?

      if msg['todo_list'].is_a?(Hash)
        todo = msg['todo_list']
        title = flatten_text(todo['title']).strip
        lines = []
        lines << "[Checklist] #{title}".strip if title.present?
        Array(todo['answers']).each do |ans|
          item_text = flatten_text(ans.is_a?(Hash) ? ans['text'] : ans).strip
          lines << "- [ ] #{item_text}" if item_text.present?
        end
        parts << lines.join("\n") if lines.any?
      end

      if msg['poll'].is_a?(Hash)
        poll = msg['poll']
        q = flatten_text(poll['question']).strip
        lines = []
        lines << "[Poll] #{q}".strip if q.present?
        Array(poll['answers']).each do |ans|
          item_text = flatten_text(ans.is_a?(Hash) ? ans['text'] : ans).strip
          lines << "- #{item_text}" if item_text.present?
        end
        parts << lines.join("\n") if lines.any?
      end

      if parts.empty? && msg['media_type'].to_s == 'sticker'
        emoji = msg['sticker_emoji'].to_s.strip
        parts << (emoji.present? ? "[Sticker #{emoji}]" : '[Sticker]')
      end

      parts.join("\n\n")
    end

    def mysql_utf8mb3?
      conn = ActiveRecord::Base.connection
      return false unless conn.adapter_name.to_s.match?(/mysql/i)

      row = conn.select_one(
        "SELECT CHARACTER_SET_NAME FROM information_schema.COLUMNS " \
        "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'journals' AND COLUMN_NAME = 'notes'"
      )
      charset = row && (row['CHARACTER_SET_NAME'] || row['character_set_name'])
      charset.present? && charset.to_s.downcase != 'utf8mb4'
    rescue StandardError
      false
    end

    def sanitize_db_text(text, strip_4byte: false, fallback: nil)
      str = text.to_s
      if strip_4byte
        str = str.gsub(/[\u{10000}-\u{10FFFF}]/, '')
        str = str.gsub(/\A[\uFE00-\uFE0F\u200D\s]+\z/, '')
        str = str.gsub(/\[Sticker\s+\]/, '[Sticker]')
      end
      str = str.strip
      str.present? ? str : fallback.to_s
    end

    def parse_export(json_path, closed_thread_ids: nil, title_overrides: nil)
      data = JSON.parse(File.read(json_path))
      export_dir = File.dirname(json_path)
      raw_id_text = data['id'].to_s
      raw_id = raw_id_text.to_i
      chat_id = if raw_id_text.start_with?('-100')
                  raw_id_text
                elsif raw_id.positive? && (data['type'].to_s.include?('supergroup') || data['type'].to_s.include?('channel'))
                  "-100#{raw_id}"
                else
                  raw_id_text
                end

      topics = {}
      messages = Array(data['messages'])
      msg_to_thread = {}

      messages.each do |msg|
        next unless msg['action'] == 'topic_created'

        thread_id = msg['id'].to_i
        next if thread_id <= 0
        topics[thread_id] ||= { thread_id: thread_id, title: msg['title'].to_s.strip,
                                created_at: parse_time(msg), closed: false, closed_at: nil,
                                topic_edits: [], messages: [] }
        msg_to_thread[thread_id] = thread_id
      end

      messages.each do |msg|
        reply_to = (msg['reply_to_message_id'] || msg['reply_to_top_id'])
        reply_to = reply_to.to_i if reply_to
        thread_id = reply_to ? (topics.key?(reply_to) ? reply_to : msg_to_thread[reply_to]) : nil

        message_id = msg['id'].to_i
        msg_to_thread[message_id] = thread_id if thread_id && message_id.positive?

        if msg['type'] == 'service' && thread_id && topics[thread_id]
          topic = topics[thread_id]
          action = msg['action'].to_s

          if action == 'topic_edit' && msg['new_title'].present?
            topic[:title] = msg['new_title'].to_s.strip
          end

          if msg.key?('new_closed') || msg.key?('closed')
            closed = msg.key?('new_closed') ? msg['new_closed'] : msg['closed']
            topic[:closed] = ActiveModel::Type::Boolean.new.cast(closed)
            topic[:closed_at] = topic[:closed] ? parse_time(msg) : nil
          elsif action == 'topic_closed' || action == 'forum_topic_closed'
            topic[:closed] = true
            topic[:closed_at] = parse_time(msg)
          elsif action == 'topic_reopened' || action == 'forum_topic_reopened'
            topic[:closed] = false
            topic[:closed_at] = nil
          elsif action == 'topic_edit'
            has_title = msg['new_title'].present?
            has_icon = msg['new_icon_emoji_id'].present? && msg['new_icon_emoji_id'].to_i != 0
            unless has_title || has_icon
              topic[:topic_edits] << parse_time(msg)
              topic[:closed] = !topic[:closed]
              topic[:closed_at] = topic[:closed] ? parse_time(msg) : nil
            end
          end
        end

        if msg['type'] == 'message' && thread_id && topics[thread_id]
          is_sticker = msg['media_type'].to_s == 'sticker'
          media = is_sticker ? nil : (msg['photo'] || msg['file'])
          media_rel_path = nil
          raw_media_note = nil
          if media.present?
            candidate = media.to_s
            if !candidate.start_with?('(')
              full_path = File.expand_path(candidate, export_dir)
              if full_path.start_with?(export_dir + File::SEPARATOR) && File.file?(full_path)
                media_rel_path = candidate
              else
                raw_media_note = candidate
              end
            else
              raw_media_note = candidate
            end
          end

          topics[thread_id][:messages] << {
            id: message_id,
            date: parse_time(msg),
            from: msg['from'].to_s.strip,
            from_id: msg['from_id'].to_s.strip,
            text: format_rich_message_text(msg),
            media_rel_path: media_rel_path,
            file_name: msg['file_name'].to_s.strip.presence,
            mime_type: msg['mime_type'].to_s.strip.presence,
            raw_media_note: raw_media_note
          }
        end
      end

      if title_overrides.is_a?(Hash)
        title_overrides.each do |tid, new_title|
          topic = topics[tid.to_i]
          topic[:title] = new_title.to_s.strip if topic && new_title.to_s.strip.present?
        end
      end

      if closed_thread_ids
        override = Array(closed_thread_ids).map(&:to_i)
        topics.each_value do |topic|
          topic[:closed] = override.include?(topic[:thread_id])
          topic[:closed_at] ||= topic[:messages].last&.dig(:date) || topic[:created_at]
        end
      end

      { chat_id: chat_id, chat_name: data['name'], export_dir: export_dir, topics: topics.values }
    end

    def resolve_user(from_name:, from_id:, chat_id:, client: nil, user_id_usernames: nil, cache: {})
      key = from_id.presence || from_name.presence
      return cache[key] if key && cache.key?(key)

      mapped = nil
      attribution = from_name.to_s.strip.presence
      if (match = from_id.to_s.strip.match(/\Auser(\d+)\z/))
        tg_uid = match[1]
        pre_username = user_id_usernames && (user_id_usernames[tg_uid] || user_id_usernames[tg_uid.to_i] || user_id_usernames[from_id.to_s.strip])
        if pre_username.present?
          mapped = TgChatUserMapping.find_user_by_telegram_username(pre_username)
          attribution = '@' + pre_username.to_s.delete_prefix('@')
        elsif client
          begin
            member = client.get_chat_member(chat_id: chat_id, user_id: tg_uid.to_i)
            username = member.dig('user', 'username') if member.respond_to?(:dig)
            if username.present?
              mapped = TgChatUserMapping.find_user_by_telegram_username(username)
              attribution = '@' + username.to_s.delete_prefix('@')
            end
          rescue StandardError
            mapped = nil
          end
        end
      end

      unless mapped
        if from_name.present?
          active_users = defined?(User.active) ? User.active : User.where(status: User::STATUS_ACTIVE)
          mapped = active_users.find { |user| user.name.casecmp?(from_name) }
          mapped ||= TgChatUserMapping.find_user_by_telegram_username(from_name)
        end
        attribution = '@' + attribution.delete_prefix('@') if mapped && from_name.to_s.start_with?('@')
      end

      result = [mapped, (attribution || from_id.to_s.strip.presence)]
      cache[key] = result if key
      result
    end

    def media_path(export_dir, relative_path)
      return nil if relative_path.blank?
      path = File.expand_path(relative_path, export_dir)
      return nil unless path.start_with?(export_dir + File::SEPARATOR)
      File.file?(path) ? path : nil
    end

    def description_for(topic, first_msg, mapped_user, label)
      description = first_msg ? first_msg[:text].to_s : ''
      if description.blank?
        filename = first_msg && first_msg[:media_rel_path].present? ? File.basename(first_msg[:media_rel_path]) : nil
        description = filename || '(No text in initial Telegram message)' 
      end
      description = "#{description}\n[Telegram: #{label}]" if mapped_user.nil? && label.present?
      description
    end

    def attach_file(issue, user, journal, path, original_filename: nil, content_type: nil)
      return unless path && File.file?(path)
      return if File.size(path).zero?

      filename = original_filename.presence || File.basename(path)
      mime = content_type.presence || 'application/octet-stream'
      upload = ActionDispatch::Http::UploadedFile.new(
        tempfile: File.open(path, 'rb'), filename: filename,
        type: mime
      )
      attachment = Attachment.create!(container: issue, file: upload, author: user, filename: filename)
      journal.journalize_attachment(attachment, :added) if journal.respond_to?(:journalize_attachment)
      attachment
    rescue NameError, NoMethodError
      attachment = Attachment.new(container: issue, author: user, filename: filename)
      attachment.save! if attachment.respond_to?(:save!)
      journal.journalize_attachment(attachment, :added) if journal.respond_to?(:journalize_attachment)
      attachment
    rescue ActiveRecord::RecordInvalid, StandardError => e
      Rails.logger.warn("[redmine_tg_chat] skipped attachment #{filename} during import: #{e.class}: #{e.message}")
      nil
    ensure
      upload&.tempfile&.close rescue nil
    end

    def without_mail_delivery
      if defined?(Mailer) && Mailer.respond_to?(:with_deliveries)
        Mailer.with_deliveries(false) { yield }
      else
        yield
      end
    end

    def import_closed_topics!(json_path:, project_identifier:, tracker_name: nil,
                              closed_status_name: nil, chat_id_override: nil, dry_run: false,
                              closed_thread_ids: nil, title_overrides: nil,
                              resolve_via_telegram: true, client: nil,
                              user_id_usernames: nil, close_issues: true)
      raise ArgumentError, 'project_identifier is required' if project_identifier.blank?

      parsed = parse_export(json_path, closed_thread_ids: closed_thread_ids, title_overrides: title_overrides)
      chat_id = (chat_id_override.presence || parsed[:chat_id]).to_s
      project = Project.find_by!(identifier: project_identifier)
      tracker = if tracker_name.present?
                  project.trackers.find { |item| item.name.to_s.casecmp?(tracker_name) }
                else
                  project.trackers.first
                end
      raise ArgumentError, "Tracker '#{tracker_name}' was not found in project '#{project_identifier}'" unless tracker

      closed_status = nil
      if close_issues
        if closed_status_name.present?
          closed_status = IssueStatus.find_by(is_closed: true, name: closed_status_name)
          unless closed_status
            closed_status = IssueStatus.where(is_closed: true).find { |status| status.name.to_s.casecmp?(closed_status_name) }
          end
        else
          closed_status = IssueStatus.find_by(is_closed: true) || Array(IssueStatus.where(is_closed: true)).first
        end
        raise ArgumentError, "Closed issue status '#{closed_status_name}' was not found" unless closed_status
      end

      open_status = IssueStatus.find_by(is_closed: false)
      open_status ||= IssueStatus.sorted.first rescue nil

      closed_topics = parsed[:topics].select { |topic| topic[:closed] }
      skipped_existing = 0
      closed_topics.reject! do |topic|
        exists = TgChatIssueTopic.find_by_topic(chat_id, topic[:thread_id]).present?
        skipped_existing += 1 if exists
        exists
      end

      if dry_run
        return { chat_id: chat_id, total_topics: parsed[:topics].length,
                 closed_topics_count: closed_topics.length + skipped_existing,
                 skipped_existing: skipped_existing,
                 to_import: closed_topics.map { |topic| { thread_id: topic[:thread_id], title: topic[:title], messages_count: topic[:messages].length } } }
      end

      imported = []
      cache = {}
      tg_client = resolve_via_telegram ? (client || TelegramClient.new) : nil
      strip_4byte = mysql_utf8mb3?

      without_mail_delivery do
        closed_topics.each do |topic|
          SyncContext.suppress_redmine_to_telegram do
            ActiveRecord::Base.transaction do
              first_msg = topic[:messages].first
              first_time = first_msg&.dig(:date) || topic[:created_at] || Time.current
              mapped_user, label = resolve_user(from_name: first_msg&.dig(:from), from_id: first_msg&.dig(:from_id),
                                                 chat_id: chat_id, client: tg_client,
                                                 user_id_usernames: user_id_usernames, cache: cache)
              author = mapped_user || Configuration.fallback_bot_user
              description = sanitize_db_text(
                description_for(topic, first_msg, mapped_user, label),
                strip_4byte: strip_4byte,
                fallback: '(Emoji / non-BMP message)'
              )
              raw_subject = sanitize_db_text(
                topic[:title],
                strip_4byte: strip_4byte,
                fallback: "Telegram topic ##{topic[:thread_id]}"
              ).slice(0, 255)

              issue = Issue.new(project: project, tracker: tracker, status: open_status,
                                priority: (IssuePriority.default rescue nil) || (IssuePriority.first rescue nil),
                                author: author, subject: raw_subject,
                                description: description)
              issue.save!

              if first_msg && first_msg[:media_rel_path].present?
                path = media_path(parsed[:export_dir], first_msg[:media_rel_path])
                attach_file(issue, author, nil, path,
                            original_filename: first_msg[:file_name],
                            content_type: first_msg[:mime_type]) if path
              end

              issue.update_columns(created_on: first_time, updated_on: first_time) if issue.class.column_names.include?('created_on')

              TgChatSyncedMessage.create!(issue: issue, chat_id: chat_id,
                                          message_thread_id: topic[:thread_id],
                                          telegram_message_id: first_msg&.dig(:id),
                                          direction: 'telegram_to_redmine',
                                          sync_key: "in:#{chat_id}:#{first_msg&.dig(:id) || "topic:#{topic[:thread_id]}"}:att:0")

              topic[:messages].drop(1).each do |msg|
                next if msg[:text].blank? && msg[:media_rel_path].blank?

                issue = issue.class.find(issue.id)
                mapped_u, journal_label = resolve_user(from_name: msg[:from], from_id: msg[:from_id],
                                                       chat_id: chat_id, client: tg_client,
                                                       user_id_usernames: user_id_usernames, cache: cache)
                journal_user = mapped_u || Configuration.fallback_bot_user
                raw_note = msg[:text].presence || 'Attachment shared via Telegram'
                note = sanitize_db_text(
                  raw_note,
                  strip_4byte: strip_4byte,
                  fallback: (msg[:media_rel_path].present? ? 'Attachment shared via Telegram' : '[Emoji]')
                )
                note = "#{note}\n[Telegram: #{journal_label}]" if mapped_u.nil? && journal_label.present?
                journal = issue.init_journal(journal_user, note)

                if msg[:media_rel_path].present?
                  path = media_path(parsed[:export_dir], msg[:media_rel_path])
                  if path
                    attach_file(issue, journal_user, journal, path,
                                original_filename: msg[:file_name],
                                content_type: msg[:mime_type])
                    if issue.respond_to?(:lock_version=) && issue.class.column_names.include?('lock_version')
                      issue.lock_version = issue.class.where(id: issue.id).pick(:lock_version)
                    end
                  end
                end

                issue.save!
                created_journal = begin
                  issue.current_journal
                rescue StandardError
                  nil
                end
                created_journal ||= issue.journals.reorder(id: :desc).first rescue nil
                if created_journal && (!created_journal.respond_to?(:persisted?) || !created_journal.persisted?)
                  created_journal = nil
                end
                created_journal.update_columns(created_on: msg[:date]) if created_journal && msg[:date] && created_journal.class.column_names.include?('created_on')

                unless msg[:id] && TgChatSyncedMessage.exists?(telegram_message_id: msg[:id])
                  TgChatSyncedMessage.create!(issue: issue, journal: created_journal,
                                              chat_id: chat_id, message_thread_id: topic[:thread_id],
                                              telegram_message_id: msg[:id], direction: 'telegram_to_redmine',
                                              sync_key: "in:#{chat_id}:#{msg[:id]}:att:0")
                end
              end

              if close_issues
                close_time = topic[:closed_at] || topic[:messages].last&.dig(:date) || first_time
                issue = issue.class.find(issue.id)
                issue.init_journal(Configuration.fallback_bot_user, "Imported closed Telegram topic ##{topic[:thread_id]}")
                issue.status = closed_status
                issue.save!
                closing_journal = begin
                  issue.current_journal
                rescue StandardError
                  nil
                end
                closing_journal ||= issue.journals.reorder(id: :desc).first rescue nil
                if closing_journal && (!closing_journal.respond_to?(:persisted?) || !closing_journal.persisted?)
                  closing_journal = nil
                end
                closing_journal.update_columns(created_on: close_time) if closing_journal && closing_journal.class.column_names.include?('created_on')

                TgChatSyncedMessage.create!(issue: issue, journal: closing_journal,
                                            chat_id: chat_id, message_thread_id: topic[:thread_id],
                                            telegram_message_id: nil, direction: 'telegram_to_redmine',
                                            sync_key: "in:#{chat_id}:close:#{topic[:thread_id]}")

                if issue.class.column_names.include?('closed_on')
                  cols = { closed_on: close_time, updated_on: close_time }
                  cols[:created_on] = first_time if issue.class.column_names.include?('created_on')
                  issue.update_columns(cols)
                end

                TgChatIssueTopic.create!(issue: issue, project: project, chat_id: chat_id,
                                         message_thread_id: topic[:thread_id], conversation_active: false,
                                         closed_at: close_time)
              else
                last_time = topic[:messages].last&.dig(:date) || first_time
                if issue.class.column_names.include?('created_on')
                  issue.update_columns(created_on: first_time, updated_on: last_time)
                end

                TgChatIssueTopic.create!(issue: issue, project: project, chat_id: chat_id,
                                         message_thread_id: topic[:thread_id],
                                         conversation_active: Configuration.default_conversation_active?,
                                         closed_at: nil)
              end

              imported << { issue_id: issue.id, thread_id: topic[:thread_id], subject: issue.subject,
                            messages_count: topic[:messages].length }
            end
          end
        end
      end

      { imported_issues: imported }
    end
  end
end
