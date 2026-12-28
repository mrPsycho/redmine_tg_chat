require 'stringio'

module RedmineTgChat
  module InboundHandler
    class UploadedIo
      attr_reader :original_filename, :content_type

      def initialize(bytes, original_filename, content_type)
        @io = StringIO.new(bytes)
        @original_filename = original_filename
        @content_type = content_type
      end

      def read(*args)
        @io.read(*args)
      end

      def rewind
        @io.rewind
      end

      def size
        @io.size
      end

      def eof?
        @io.eof?
      end

      def close
        @io.close
      end
    end

    module_function

    def process_update(update_hash)
      message = update_hash['message'] || update_hash[:message]
      message ||= update_hash if update_hash.is_a?(Hash) &&
                                (update_hash['chat'] || update_hash[:chat])
      return unless message

      chat_id = message.dig('chat', 'id') || message.dig(:chat, :id)
      thread_id = message['message_thread_id'] || message[:message_thread_id]
      return unless chat_id && thread_id

      topic = TgChatIssueTopic.find_by_topic(chat_id, thread_id)
      return unless topic

      issue = topic.issue
      return unless issue

      telegram_message_id = message['message_id'] || message[:message_id]
      if telegram_message_id && TgChatSyncedMessage.exists?(issue_id: issue.id,
                                                            direction: 'telegram_to_redmine',
                                                            telegram_message_id: telegram_message_id)
        return
      end

      from = message['from'] || message[:from] || {}
      return if from['is_bot'] == true || from[:is_bot] == true

      if message.key?('forum_topic_closed') || message.key?(:forum_topic_closed)
        if topic.respond_to?(:closed_at) && topic.closed_at.nil?
          topic.update_columns(closed_at: Time.current, updated_at: Time.current)
        end
        return
      end
      if message.key?('forum_topic_reopened') || message.key?(:forum_topic_reopened)
        if topic.respond_to?(:closed_at) && topic.closed_at.present? && !TopicLifecycle.issue_closed?(issue)
          topic.update_columns(closed_at: nil, updated_at: Time.current)
        end
        return
      end

      text = message['text'] || message[:text] || message['caption'] || message[:caption]
      command_match = extract_bot_command(message)

      if command_match
        command = command_match[1].downcase
        suffix = command_match[2]
        args = command_match[3]
        return unless matches_bot_username?(suffix)

        case command
        when 'start_conversation'
          start_conversation(topic, issue, chat_id, thread_id)
        when 'stop_conversation'
          stop_conversation(topic, issue, chat_id, thread_id)
        when 'reply'
          reply_command(topic, issue, from, args, message, chat_id, thread_id)
        when 'note'
          note_command(topic, issue, from, args, message, chat_id, thread_id)
        when 'status'
          status_command(topic, issue, from, args, chat_id, thread_id, telegram_message_id)
        when 'assign'
          assign_command(topic, issue, from, args, chat_id, thread_id, telegram_message_id)
        when 'watch'
          watch_command(topic, issue, from, chat_id, thread_id)
        when 'help'
          send_reply(topic, chat_id, thread_id,
                     'Commands: /reply, /note, /start_conversation, /stop_conversation, /status, /assign, /watch, /help')
        end
        return
      end

      return unless topic.conversation_active?

      sync_conversation_message(topic, issue, message, from, text, telegram_message_id)
    end

    def extract_bot_command(message)
      forwarded_key = %w[forward_origin forward_date forward_from forward_from_chat forward_sender_name].any? do |key|
        message.key?(key) || message.key?(key.to_sym)
      end
      return nil if forwarded_key

      text_key_present = message.key?('text') || message.key?(:text)
      caption_key_present = message.key?('caption') || message.key?(:caption)

      body_kind = if text_key_present
                    'text'
                  elsif caption_key_present
                    'caption'
                  end
      return nil unless body_kind

      raw_text = if body_kind == 'text'
                   message['text'] || message[:text]
                 else
                   message['caption'] || message[:caption]
                 end
      return nil unless raw_text.is_a?(String)

      command_match = raw_text.rstrip.match(%r{\A/(start_conversation|stop_conversation|reply|note|status|assign|watch|help)(?:@([^\s]+))?(?:\s+(.*))?\z}mi)
      return nil unless command_match

      entities_key = body_kind == 'text' ? 'entities' : 'caption_entities'
      entities_key_present = message.key?(entities_key) || message.key?(entities_key.to_sym)
      return command_match unless entities_key_present

      entities = message[entities_key] || message[entities_key.to_sym]
      return command_match if entities.nil?
      return nil unless entities.is_a?(Array)

      command = command_match[1]
      suffix = command_match[2]
      command_token = "/#{command}#{suffix.present? ? "@#{suffix}" : ''}"
      cmd_len = command_token.encode(Encoding::UTF_16LE).bytesize / 2

      blocked_types = %w[code pre blockquote expandable_blockquote spoiler]
      overlapping_block = entities.any? do |entity|
        next false unless entity.is_a?(Hash)

        offset = entity['offset'] || entity[:offset]
        length = entity['length'] || entity[:length]
        type = entity['type'] || entity[:type]
        offset.is_a?(Numeric) && length.is_a?(Numeric) &&
          offset < cmd_len && (offset + length) > 0 && blocked_types.include?(type.to_s)
      end
      return nil if overlapping_block

      bot_command = entities.any? do |entity|
        next false unless entity.is_a?(Hash)

        type = entity['type'] || entity[:type]
        offset = entity['offset'] || entity[:offset]
        length = entity['length'] || entity[:length]
        type.to_s == 'bot_command' && offset == 0 && length == cmd_len
      end
      return nil unless bot_command

      command_match
    end

    def start_conversation(topic, issue, chat_id, thread_id)
      topic.update!(conversation_active: true)
      send_reply(topic, chat_id, thread_id,
                 "Conversation mode enabled. Messages in this topic will be posted to Redmine issue ##{issue.id}.")
    end

    def stop_conversation(topic, issue, chat_id, thread_id)
      topic.update!(conversation_active: false)
      send_reply(topic, chat_id, thread_id,
                 "Conversation mode paused. Messages in this topic will no longer be sent to Redmine issue ##{issue.id}.")
    end

    def reply_command(topic, issue, from, args, message, chat_id, thread_id)
      create_explicit_journal(topic, issue, from, args, message, false, chat_id, thread_id)
    end

    def note_command(topic, issue, from, args, message, chat_id, thread_id)
      create_explicit_journal(topic, issue, from, args, message, true, chat_id, thread_id)
    end

    def create_explicit_journal(topic, issue, from, args, message, private_note, chat_id, thread_id)
      replied = message['reply_to_message'] || message[:reply_to_message] || {}
      text = args.to_s.strip
      if text.blank? && replied.present?
        text = (replied['text'] || replied[:text] || replied['caption'] || replied[:caption]).to_s.strip
        message = replied if extract_attachments(replied).present?
      end
      attachments = extract_attachments(message)
      if text.blank? && attachments.empty?
        hint = private_note ? 'Usage: /note <internal message> (or reply to a message with /note)' :
                              'Usage: /reply <message to client> (or reply to a message with /reply)'
        send_reply(topic, chat_id, thread_id, hint)
        return
      end

      mapped = mapped_user(from)
      user = mapped || Configuration.fallback_bot_user
      note = text.presence || (attachments.present? ? 'Attachment shared via Telegram' : nil)
      note = "#{note}\n[Telegram: #{sender_label(from)}]".strip if mapped.nil? && note.present?
      begin
        SyncContext.suppress_redmine_to_telegram do
          journal = issue.init_journal(user, note)
          journal.private_notes = true if private_note && journal.respond_to?(:private_notes=)
          attachments.each do |upload|
            attachment = create_attachment(issue, user, upload)
            if attachment
              journal.journalize_attachment(attachment, :added) if journal.respond_to?(:journalize_attachment)
            end
          end
          issue.save!
        end
        created_journal = issue.current_journal rescue issue.journals.reorder(id: :desc).first rescue nil
        telegram_message_id = message['message_id'] || message[:message_id]
        record_synced_message(issue, topic, telegram_message_id, journal: created_journal)
        if private_note
          send_reply(topic, chat_id, thread_id,
                     "🔒 Private note saved to Redmine issue ##{issue.id}.")
        else
          send_reply(topic, chat_id, thread_id,
                     "Public reply posted to Redmine issue ##{issue.id}.")
        end
      rescue StandardError => e
        Rails.logger.warn("[redmine_tg_chat] explicit Telegram journal failed: #{e.class}: #{e.message}")
        send_reply(topic, chat_id, thread_id, 'Failed to save the message to Redmine.')
      end
    end

    def status_command(topic, issue, from, value, chat_id, thread_id, telegram_message_id = nil)
      mapped_user = mapped_user(from)
      author_user = mapped_user || Configuration.fallback_bot_user

      if value.blank?
        hint = allowed_status_hint(issue, mapped_user)
        send_reply(topic, chat_id, thread_id,
                   "Current status: #{issue.status.name}. Allowed statuses: #{hint}")
        return
      end

      target = find_allowed_status(issue, mapped_user, value)
      unless target
        send_reply(topic, chat_id, thread_id,
                   "Invalid status #{Formatter.escape(value)}. Allowed statuses: #{allowed_status_hint(issue, mapped_user)}")
        return
      end

      sender_label = sender_label(from)
      begin
        SyncContext.suppress_redmine_to_telegram do
          issue.init_journal(author_user, "Status changed via Telegram by #{sender_label}")
          issue.status = target
          issue.save!
        end
        created_journal = issue.current_journal rescue nil
        record_synced_message(issue, topic, telegram_message_id, journal: created_journal)
        send_reply(topic, chat_id, thread_id, "Issue ##{issue.id} status changed to #{target.name}.")
        TopicLifecycle.sync_issue_closure_state(issue, topic: topic)
      rescue StandardError => e
        Rails.logger.warn("[redmine_tg_chat] status update failed: #{e.class}: #{e.message}")
        send_reply(topic, chat_id, thread_id,
                   "Status change failed. Allowed statuses: #{allowed_status_hint(issue, mapped_user)}")
      end
    end

    def watch_command(topic, issue, from, chat_id, thread_id)
      user = mapped_user(from)
      unless user
        send_reply(topic, chat_id, thread_id,
                   'Set your Telegram username in Redmine under My account -> Preferences before using /watch.')
        return
      end

      issue.add_watcher(user) unless issue.watcher_user_ids.include?(user.id)
      send_reply(topic, chat_id, thread_id, "#{sender_label(from)} is now watching issue ##{issue.id}.")
    end

    def assign_command(topic, issue, from, target, chat_id, thread_id, telegram_message_id = nil)
      users = begin
        issue.assignable_users.to_a
      rescue StandardError
        []
      end

      if target.blank?
        current = begin
          issue.assigned_to&.name
        rescue StandardError
          nil
        end
        hint = users.map(&:name).join(', ').presence || 'none'
        send_reply(topic, chat_id, thread_id,
                   "Current assignee: #{current || 'Unassigned'}. Assignable users: #{hint}")
        return
      end

      target_user = if %w[none clear unassign -].include?(target.downcase)
                      nil
                    elsif target.downcase == 'me'
                      mapped_user(from)
                      unless mapped_user(from)
                        send_reply(topic, chat_id, thread_id,
                                   'Set your Telegram username in Redmine under My account -> Preferences before using /assign me.')
                        return
                      end
                      mapped_user(from)
                    else
                      find_assignable_user(users, target)
                    end

      if target.downcase != 'none' && !%w[clear unassign -].include?(target.downcase) &&
         target.downcase != 'me' && target_user.nil?
        hint = users.map(&:name).join(', ').presence || 'none'
        send_reply(topic, chat_id, thread_id, "Could not match assignee #{Formatter.escape(target)}. Assignable users: #{hint}")
        return
      end

      if target_user && users.present? && !users.any? { |user| user.id == target_user.id }
        send_reply(topic, chat_id, thread_id,
                   "#{target_user.name} is not assignable to issue ##{issue.id}.")
        return
      end

      author = mapped_user(from) || Configuration.fallback_bot_user
      begin
        SyncContext.suppress_redmine_to_telegram do
          issue.init_journal(author, "Assignee changed via Telegram by #{sender_label(from)}")
          issue.assigned_to = target_user
          issue.save!
        end
        created_journal = issue.current_journal rescue nil
        record_synced_message(issue, topic, telegram_message_id, journal: created_journal)
        send_reply(topic, chat_id, thread_id,
                   "Issue ##{issue.id} assigned to #{target_user&.name || 'nobody'}.")
      rescue StandardError => e
        Rails.logger.warn("[redmine_tg_chat] assign update failed: #{e.class}: #{e.message}")
        send_reply(topic, chat_id, thread_id, 'Failed to assign the issue.')
      end
    end

    def sync_conversation_message(topic, issue, message, from, text, telegram_message_id)
      username = from['username'] || from[:username]
      mapped = username.present? ? TgChatUserMapping.find_user_by_telegram_username(username) : nil
      author = mapped || Configuration.fallback_bot_user

      note_parts = []
      unless mapped
        note_parts << "[Telegram: #{sender_label(from)}]"
      end
      note_parts << text.to_s.strip if text.to_s.strip.present?
      note = note_parts.join("\n")

      attachments = extract_attachments(message)
      note = '[Telegram attachment]' if note.blank? && attachments.present?
      note = '[Telegram message]' if note.blank?

      begin
        created_attachment_ids = []
        SyncContext.suppress_redmine_to_telegram do
          journal = issue.init_journal(author, note)
          attachments.each do |upload|
            attachment = create_attachment(issue, author, upload)
            if attachment
              created_attachment_ids << attachment.id
              if journal.respond_to?(:journalize_attachment)
                journal.journalize_attachment(attachment, :added)
              else
                journal.details.build(property: 'attachment', prop_key: attachment.id.to_s,
                                      value: attachment.filename)
              end
            end
          end
          issue.save!
        end

        created_journal = issue.current_journal rescue nil
        record_synced_message(issue, topic, telegram_message_id, journal: created_journal)
        created_attachment_ids.each do |attachment_id|
          attachment = Attachment.find_by(id: attachment_id)
          if attachment
            record_synced_message(issue, topic, telegram_message_id, attachment: attachment, journal: created_journal)
          end
        end
      rescue StandardError => e
        Rails.logger.warn("[redmine_tg_chat] Telegram-to-Redmine sync failed: #{e.class}: #{e.message}")
      end
    end

    def extract_attachments(message)
      uploads = []
      photo = message['photo'] || message[:photo]
      if photo.is_a?(Array) && photo.present?
        selected = photo.max_by { |item| item['file_size'] || item[:file_size] || 0 } || photo.last
        uploads << attachment_descriptor(selected, "telegram_photo_#{message['message_id'] || message[:message_id]}.jpg", 'image/jpeg')
      end

      %w[document video audio voice animation].each do |kind|
        object = message[kind] || message[kind.to_sym]
        next unless object

        filename = object['file_name'] || object[:file_name]
        mime_type = object['mime_type'] || object[:mime_type]
        filename ||= default_filename(kind, message)
        mime_type ||= default_mime_type(kind)
        uploads << attachment_descriptor(object, filename, mime_type)
      end
      uploads.compact
    end

    def attachment_descriptor(object, filename, content_type)
      file_id = object['file_id'] || object[:file_id]
      return unless file_id

      { file_id: file_id, filename: filename, content_type: content_type }
    end

    def create_attachment(issue, author, upload)
      client = TelegramClient.new
      file_data = client.get_file(upload[:file_id])
      file_path = file_data['file_path'] || file_data[:file_path]
      return unless file_path

      bytes = client.download_file(file_path)
      uploaded_io = UploadedIo.new(bytes, upload[:filename], upload[:content_type])
      attachment = Attachment.new(file: uploaded_io,
                                  filename: upload[:filename],
                                  content_type: upload[:content_type],
                                  author: author,
                                  container: issue)
      attachment.save!
      attachment
    rescue TelegramClient::ApiError => e
      Rails.logger.warn("[redmine_tg_chat] Telegram attachment download failed (#{e.error_code}): #{e.description}")
      nil
    end

    def record_synced_message(issue, topic, telegram_message_id, attachment: nil, journal: nil)
      return unless telegram_message_id
      return unless issue.is_a?(Issue)

      sync_key = "in:#{topic.chat_id}:#{telegram_message_id}:att:#{attachment&.id || 0}"
      begin
        TgChatSyncedMessage.create!(issue: issue, attachment: attachment, journal: journal,
                                    chat_id: topic.chat_id,
                                    message_thread_id: topic.message_thread_id,
                                    telegram_message_id: telegram_message_id,
                                    direction: 'telegram_to_redmine',
                                    sync_key: sync_key)
      rescue ActiveRecord::RecordNotUnique
        nil
      end
    end

    def find_assignable_user(users, target)
      text = target.to_s.strip
      return nil if text.blank?

      exact_username = users.find do |user|
        username = begin
          TgChatUserMapping.find_by(user_id: user.id)&.telegram_username
        rescue StandardError
          nil
        end
        username.present? && "@#{username}".casecmp?(text) ||
          username.present? && username.casecmp?(text.sub(/\A@/, ''))
      end
      return exact_username if exact_username

      exact = users.find { |user| user.login.to_s.casecmp?(text) } if users.all? { |u| u.respond_to?(:login) }
      return exact if exact

      if text.match?(/\A\d+\z/)
        by_id = users.find { |user| user.id.to_s == text }
        return by_id if by_id
      end

      exact_name = users.find { |user| user.name.casecmp?(text) }
      return exact_name if exact_name

      matches = users.select do |user|
        name = user.name.to_s.downcase
        name.include?(text.downcase) || name.start_with?(text.downcase)
      end
      matches.one? ? matches.first : nil
    end

    def find_allowed_status(issue, author, value)
      statuses = if author && !author.anonymous?
                   issue.new_statuses_allowed_to(author)
                 else
                   IssueStatus.sorted
                 end
      statuses = Array(statuses)

      text = value.to_s.strip
      return nil if text.blank?

      exact = statuses.find { |status| status.name.casecmp?(text) }
      return exact if exact

      if text.match?(/\A\d+\z/)
        by_id = statuses.find { |status| status.id.to_s == text }
        return by_id if by_id
      end

      prefix = statuses.select { |status| status.name.downcase.start_with?(text.downcase) }
      prefix.one? ? prefix.first : nil
    end

    def allowed_status_hint(issue, author)
      statuses = if author && !author.anonymous?
                   issue.new_statuses_allowed_to(author)
                 else
                   IssueStatus.sorted
                 end
      Array(statuses).map(&:name).join(', ').presence || 'none'
    end

    def mapped_user(from)
      username = from['username'] || from[:username]
      return nil if username.blank?

      TgChatUserMapping.find_user_by_telegram_username(username)
    end

    def sender_label(from)
      first = from['first_name'] || from[:first_name]
      last = from['last_name'] || from[:last_name]
      username = from['username'] || from[:username]
      name = [first, last].compact.join(' ').strip
      name = username.present? ? "@#{username}" : 'Telegram user' if name.blank?
      username.present? ? "#{name} (@#{username})" : name
    end

    def send_reply(topic, chat_id, thread_id, text)
      TelegramClient.new.send_message(chat_id: chat_id, text: text,
                                      message_thread_id: thread_id)
    rescue TelegramClient::ApiError => e
      Rails.logger.warn("[redmine_tg_chat] Telegram reply failed (#{e.error_code}): #{e.description}")
    end

    def matches_bot_username?(suffix)
      return true if suffix.blank?

      actual = bot_username
      if actual.present?
        return true if suffix.casecmp?(actual)
      end

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      last_refresh = (@bot_username_refreshes || {})[suffix.downcase]
      if last_refresh && now - last_refresh < 60
        return actual.present? ? suffix.casecmp?(actual) : true
      end

      (@bot_username_refreshes ||= {})[suffix.downcase] = now
      client = TelegramClient.new
      refreshed = refresh_bot_username(client)
      return true if actual.blank? && refreshed.blank?

      suffix.casecmp?(refreshed)
    rescue StandardError => e
      Rails.logger.warn("[redmine_tg_chat] bot username refresh failed: #{TelegramClient.safe_error_message(e)}")
      actual.blank?
    end

    def refresh_bot_username(client = TelegramClient.new)
      me = client.get_me
      username = me['username'] || me[:username]
      Configuration.update_bot_username!(username)
    rescue TelegramClient::ApiError, StandardError
      nil
    end

    def bot_username
      Configuration.bot_username
    end

    def default_filename(kind, message)
      id = message['message_id'] || message[:message_id]
      case kind
      when 'video' then "telegram_video_#{id}.mp4"
      when 'audio' then "telegram_audio_#{id}.mp3"
      when 'voice' then "telegram_voice_#{id}.ogg"
      when 'animation' then "telegram_animation_#{id}.mp4"
      else "telegram_document_#{id}"
      end
    end

    def default_mime_type(kind)
      case kind
      when 'video', 'animation' then 'video/mp4'
      when 'audio', 'voice' then 'audio/ogg'
      else 'application/octet-stream'
      end
    end
  end
end
