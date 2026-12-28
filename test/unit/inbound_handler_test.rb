require_relative '../test_helper'

class InboundHandlerTest < ActiveSupport::TestCase
  Status = Struct.new(:id, :name, keyword_init: true)

  class FakeIssue
    attr_accessor :status
    attr_reader :id, :journal_count, :journal_notes, :journal_authors

    def initialize(status: Status.new(id: 1, name: 'New'), statuses: [])
      @id = 42
      @status = status
      @statuses = statuses
      @journal = nil
      @journal_count = 0
      @journal_notes = []
      @journal_authors = []
    end

    def status=(value)
      @status = value
    end

    def new_statuses_allowed_to(_user)
      @statuses
    end

    def init_journal(author, note)
      @journal_count += 1
      @journal_notes << note
      @journal_authors << author
      @journal = Struct.new(:details).new([])
      @journal.define_singleton_method(:journalize_attachment) do |_attachment, _action|
        true
      end
      @journal
    end

    def save!
      true
    end

    def add_watcher(user)
      @watcher = user
    end

    def watcher_user_ids
      []
    end
  end

  Topic = Struct.new(:issue, :chat_id, :message_thread_id, :conversation_active, keyword_init: true) do
    def update!(attributes)
      attributes.each { |key, value| public_send("#{key}=", value) }
    end

    def conversation_active?
      conversation_active
    end
  end

  def setup
    @status = Status.new(id: 1, name: 'New')
    @closed = Status.new(id: 2, name: 'Closed')
    @issue = FakeIssue.new(status: @status, statuses: [@status, @closed])
    @topic = Topic.new(issue: @issue, chat_id: '-1001', message_thread_id: 100,
                       conversation_active: false)
  end

  def message(text = nil, extra = nil, **kwargs)
    extra = extra.is_a?(Hash) ? extra : {}
    extra = extra.merge(kwargs) unless kwargs.empty?
    { 'chat' => { 'id' => '-1001' }, 'message_thread_id' => 100,
      'message_id' => 900, 'from' => { 'id' => 5, 'username' => 'alice', 'first_name' => 'Alice' }
    }.merge(extra).merge(text ? { 'text' => text } : {})
  end

  def with_topic_lookup
    TgChatIssueTopic.stub(:find_by_topic, @topic) do
      TgChatSyncedMessage.stub(:exists?, false) do
        yield
      end
    end
  end

  def test_start_conversation
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 1 }, [chat_id: '-1001', text: 'Conversation mode enabled. Messages in this topic will be posted to Redmine issue #42.', message_thread_id: 100]

    with_topic_lookup do
      RedmineTgChat::TelegramClient.stub(:new, client) do
        RedmineTgChat::InboundHandler.process_update(message('/start_conversation'))
      end
    end

    assert @topic.conversation_active?
    client.verify
  end

  def test_stop_conversation
    @topic.conversation_active = true
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 2 }, [chat_id: '-1001', text: 'Conversation mode paused. Messages in this topic will no longer be sent to Redmine issue #42.', message_thread_id: 100]

    with_topic_lookup do
      RedmineTgChat::TelegramClient.stub(:new, client) do
        RedmineTgChat::InboundHandler.process_update(message('/stop_conversation'))
      end
    end

    assert_not @topic.conversation_active?
    client.verify
  end

  def test_bug_report_sequence_syncs_only_between_conversation_commands
    Setting.plugin_redmine_tg_chat = { 'bot_username' => 'stale_bot_username' }
    client = Minitest::Mock.new
    client.expect :get_me, { 'username' => 'example_redmine_tg_bot' }, []
    client.expect :send_message, { 'message_id' => 901 }, [chat_id: '-1001', text: 'Conversation mode enabled. Messages in this topic will be posted to Redmine issue #42.', message_thread_id: 100]
    client.expect :send_message, { 'message_id' => 902 }, [chat_id: '-1001', text: 'Conversation mode paused. Messages in this topic will no longer be sent to Redmine issue #42.', message_thread_id: 100]

    fallback = Struct.new(:id, :anonymous?).new(99, false)
    RedmineTgChat::Configuration.stub(:fallback_bot_user, fallback) do
      TgChatUserMapping.stub(:find_user_by_telegram_username, nil) do
        TgChatSyncedMessage.stub(:create, true) do
          with_topic_lookup do
            RedmineTgChat::TelegramClient.stub(:new, client) do
              RedmineTgChat::InboundHandler.process_update(message('before start', 'message_id' => 800))
              assert_equal 0, @issue.journal_count

              RedmineTgChat::InboundHandler.process_update(message('/start_conversation@example_redmine_tg_bot', 'message_id' => 801))
              assert_equal 'example_redmine_tg_bot', RedmineTgChat::Configuration.bot_username
              assert @topic.conversation_active?
              assert_equal 0, @issue.journal_count

              RedmineTgChat::InboundHandler.process_update(message('testing', 'message_id' => 802))
              assert_equal 1, @issue.journal_count

              RedmineTgChat::InboundHandler.process_update(message('second message', 'message_id' => 803))
              assert_equal 2, @issue.journal_count

              RedmineTgChat::InboundHandler.process_update(message('/stop_conversation@example_redmine_tg_bot', 'message_id' => 804))
              assert_not @topic.conversation_active?
              assert_equal 2, @issue.journal_count

              RedmineTgChat::InboundHandler.process_update(message('after stop', 'message_id' => 805))
              assert_equal 2, @issue.journal_count
            end
          end
        end
      end
    end

    assert_includes @issue.journal_notes, "[Telegram: Alice (@alice)]\ntesting"
    assert_includes @issue.journal_notes, "[Telegram: Alice (@alice)]\nsecond message"
    client.verify
  end

  def test_command_for_unrelated_bot_is_ignored
    Setting.plugin_redmine_tg_chat = { 'bot_username' => 'stale_bot_username' }
    client = Minitest::Mock.new
    client.expect :get_me, { 'username' => 'example_redmine_tg_bot' }, []

    with_topic_lookup do
      RedmineTgChat::TelegramClient.stub(:new, client) do
        RedmineTgChat::InboundHandler.process_update(message('/start_conversation@unrelated_other_bot', 'message_id' => 810))
      end
    end

    assert_not @topic.conversation_active?
    assert_equal 0, @issue.journal_count
    client.verify
  end

  def test_reply_and_note_use_mapped_user_without_telegram_sender
    user = Struct.new(:id, :anonymous?).new(12, false)
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 20 }, [chat_id: '-1001', text: 'Public reply posted to Redmine issue #42.', message_thread_id: 100]
    client.expect :send_message, { 'message_id' => 21 }, [chat_id: '-1001', text: '🔒 Private note saved to Redmine issue #42.', message_thread_id: 100]

    TgChatUserMapping.stub(:find_user_by_telegram_username, user) do
      with_topic_lookup do
        RedmineTgChat::TelegramClient.stub(:new, client) do
          RedmineTgChat::InboundHandler.process_update(message('/reply hello'))
          RedmineTgChat::InboundHandler.process_update(message('/note internal'))
        end
      end
    end

    assert_equal ['hello', 'internal'], @issue.journal_notes
    assert_equal [user, user], @issue.journal_authors
    assert @issue.journal_notes.none? { |note| note.include?('[Telegram:') }
    client.verify
  end

  def test_reply_and_note_use_fallback_with_telegram_sender
    fallback = Struct.new(:id, :anonymous?).new(99, false)
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 22 }, [chat_id: '-1001', text: 'Public reply posted to Redmine issue #42.', message_thread_id: 100]
    client.expect :send_message, { 'message_id' => 23 }, [chat_id: '-1001', text: '🔒 Private note saved to Redmine issue #42.', message_thread_id: 100]

    TgChatUserMapping.stub(:find_user_by_telegram_username, nil) do
      RedmineTgChat::Configuration.stub(:fallback_bot_user, fallback) do
        with_topic_lookup do
          RedmineTgChat::TelegramClient.stub(:new, client) do
            RedmineTgChat::InboundHandler.process_update(message('/reply hello'))
            RedmineTgChat::InboundHandler.process_update(message('/note internal'))
          end
        end
      end
    end

    assert_equal [
      "hello\n[Telegram: Alice (@alice)]",
      "internal\n[Telegram: Alice (@alice)]"
    ], @issue.journal_notes
    assert_equal [fallback, fallback], @issue.journal_authors
    client.verify
  end

  def test_unknown_attachment_note_includes_telegram_sender
    fallback = Struct.new(:id, :anonymous?).new(99, false)
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 24 }, [chat_id: '-1001', text: '🔒 Private note saved to Redmine issue #42.', message_thread_id: 100]
    attachment_message = message('/note', 'document' => { 'file_id' => 'd1', 'file_name' => 'spec.pdf', 'mime_type' => 'application/pdf' })

    TgChatUserMapping.stub(:find_user_by_telegram_username, nil) do
      RedmineTgChat::Configuration.stub(:fallback_bot_user, fallback) do
        RedmineTgChat::InboundHandler.stub(:create_attachment, nil) do
          with_topic_lookup do
            RedmineTgChat::TelegramClient.stub(:new, client) do
              RedmineTgChat::InboundHandler.process_update(attachment_message)
            end
          end
        end
      end
    end

    assert_equal ["Attachment shared via Telegram\n[Telegram: Alice (@alice)]"], @issue.journal_notes
    assert_equal [fallback], @issue.journal_authors
    client.verify
  end

  def test_status_without_value_shows_status_and_allowed_statuses
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 3 }, [chat_id: '-1001', text: 'Current status: New. Allowed statuses: New, Closed', message_thread_id: 100]

    with_topic_lookup do
      RedmineTgChat::TelegramClient.stub(:new, client) do
        RedmineTgChat::InboundHandler.process_update(message('/status'))
      end
    end

    client.verify
  end

  def test_status_with_value_changes_allowed_status
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 4 }, [chat_id: '-1001', text: 'Issue #42 status changed to Closed.', message_thread_id: 100]

    TgChatUserMapping.stub(:find_user_by_telegram_username, nil) do
      RedmineTgChat::Configuration.stub(:fallback_bot_user, Struct.new(:anonymous?).new(false)) do
        with_topic_lookup do
          RedmineTgChat::TelegramClient.stub(:new, client) do
            RedmineTgChat::InboundHandler.process_update(message('/status Closed'))
          end
        end
      end
    end

    assert_equal 'Closed', @issue.status.name
    client.verify
  end

  def test_inline_code_status_is_not_executed
    client = Minitest::Mock.new
    payload = message('/status Closed', 'entities' => [{ 'offset' => 0, 'length' => 14, 'type' => 'code' }])

    with_topic_lookup do
      RedmineTgChat::TelegramClient.stub(:new, client) do
        RedmineTgChat::InboundHandler.process_update(payload)
      end
    end

    assert_equal 'New', @issue.status.name
    assert_equal 0, @issue.journal_count
    client.verify
  end

  def test_pre_status_is_not_executed
    client = Minitest::Mock.new
    payload = message('/status Closed', 'entities' => [{ 'offset' => 0, 'length' => 14, 'type' => 'pre' }])

    with_topic_lookup do
      RedmineTgChat::TelegramClient.stub(:new, client) do
        RedmineTgChat::InboundHandler.process_update(payload)
      end
    end

    assert_equal 'New', @issue.status.name
    assert_equal 0, @issue.journal_count
    client.verify
  end

  def test_inline_code_status_without_arguments_is_not_executed
    payload = message('/status', 'entities' => [{ 'offset' => 0, 'length' => 7, 'type' => 'code' }])

    with_topic_lookup do
      RedmineTgChat::InboundHandler.process_update(payload)
    end

    assert_equal 'New', @issue.status.name
  end

  def test_blockquotes_with_bot_command_are_not_executed
    %w[blockquote expandable_blockquote].each do |type|
      client = Minitest::Mock.new
      payload = message('/status Closed', 'entities' => [
        { 'offset' => 0, 'length' => 7, 'type' => 'bot_command' },
        { 'offset' => 0, 'length' => 14, 'type' => type }
      ])

      with_topic_lookup do
        RedmineTgChat::TelegramClient.stub(:new, client) do
          RedmineTgChat::InboundHandler.process_update(payload)
        end
      end

      assert_equal 'New', @issue.status.name
      assert_equal 0, @issue.journal_count
      client.verify
    end
  end

  def test_forwarded_status_with_bot_command_is_not_executed
    %w[forward_origin forward_date].each do |forward_key|
      client = Minitest::Mock.new
      payload = message('/status Closed', forward_key => forward_key == 'forward_origin' ? {} : '2026-12-28',
                        'entities' => [{ 'offset' => 0, 'length' => 7, 'type' => 'bot_command' }])

      with_topic_lookup do
        RedmineTgChat::TelegramClient.stub(:new, client) do
          RedmineTgChat::InboundHandler.process_update(payload)
        end
      end

      assert_equal 'New', @issue.status.name
      assert_equal 0, @issue.journal_count
      client.verify
    end
  end

  def test_wrapped_status_in_active_conversation_is_synced_as_note
    @topic.conversation_active = true
    fallback = Struct.new(:id, :anonymous?).new(99, false)
    payload = message('/status Closed', 'entities' => [{ 'offset' => 0, 'length' => 14, 'type' => 'code' }])

    TgChatUserMapping.stub(:find_user_by_telegram_username, nil) do
      RedmineTgChat::Configuration.stub(:fallback_bot_user, fallback) do
        with_topic_lookup do
          RedmineTgChat::InboundHandler.process_update(payload)
        end
      end
    end

    assert_equal 'New', @issue.status.name
    assert_equal 1, @issue.journal_count
    assert_includes @issue.journal_notes.first, '/status Closed'
  end

  def test_real_status_bot_command_changes_status
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 40 }, [chat_id: '-1001', text: 'Issue #42 status changed to Closed.', message_thread_id: 100]
    payload = message('/status Closed', 'entities' => [{ 'offset' => 0, 'length' => 7, 'type' => 'bot_command' }])

    TgChatUserMapping.stub(:find_user_by_telegram_username, nil) do
      RedmineTgChat::Configuration.stub(:fallback_bot_user, Struct.new(:anonymous?).new(false)) do
        with_topic_lookup do
          RedmineTgChat::TelegramClient.stub(:new, client) do
            RedmineTgChat::InboundHandler.process_update(payload)
          end
        end
      end
    end

    assert_equal 'Closed', @issue.status.name
    client.verify
  end

  def test_real_reply_with_inline_code_in_arguments
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 41 }, [chat_id: '-1001', text: 'Public reply posted to Redmine issue #42.', message_thread_id: 100]
    text = '/reply check `config.yml`'
    payload = message(text, 'entities' => [
      { 'offset' => 0, 'length' => 6, 'type' => 'bot_command' },
      { 'offset' => 13, 'length' => 12, 'type' => 'code' }
    ])

    fallback = Struct.new(:id, :anonymous?).new(99, false)
    TgChatUserMapping.stub(:find_user_by_telegram_username, nil) do
      RedmineTgChat::Configuration.stub(:fallback_bot_user, fallback) do
        with_topic_lookup do
          RedmineTgChat::TelegramClient.stub(:new, client) do
            RedmineTgChat::InboundHandler.process_update(payload)
          end
        end
      end
    end

    assert_equal ["check `config.yml`\n[Telegram: Alice (@alice)]"], @issue.journal_notes
    client.verify
  end

  def test_caption_note_bot_command_and_caption_code
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 42 }, [chat_id: '-1001', text: '🔒 Private note saved to Redmine issue #42.', message_thread_id: 100]
    payload = message(nil,
      'caption' => '/note internal',
      'document' => { 'file_id' => 'd-caption', 'file_name' => 'spec.pdf', 'mime_type' => 'application/pdf' },
      'caption_entities' => [{ 'offset' => 0, 'length' => 5, 'type' => 'bot_command' }])

    fallback = Struct.new(:id, :anonymous?).new(99, false)
    TgChatUserMapping.stub(:find_user_by_telegram_username, nil) do
      RedmineTgChat::Configuration.stub(:fallback_bot_user, fallback) do
        RedmineTgChat::InboundHandler.stub(:create_attachment, nil) do
          with_topic_lookup do
            RedmineTgChat::TelegramClient.stub(:new, client) do
              RedmineTgChat::InboundHandler.process_update(payload)
            end
          end
        end
      end
    end

    assert_equal ["internal\n[Telegram: Alice (@alice)]"], @issue.journal_notes
    client.verify

    @issue = FakeIssue.new(status: @status, statuses: [@status, @closed])
    @topic.issue = @issue
    code_payload = message(nil,
      'caption' => '/note internal',
      'caption_entities' => [{ 'offset' => 0, 'length' => 14, 'type' => 'code' }])

    with_topic_lookup do
      RedmineTgChat::InboundHandler.process_update(code_payload)
    end

    assert_equal 'New', @issue.status.name
    assert_equal 0, @issue.journal_count
  end

  def test_watch_adds_mapped_user
    user = Struct.new(:id).new(12)
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 5 }, [chat_id: '-1001', text: 'Alice (@alice) is now watching issue #42.', message_thread_id: 100]

    TgChatUserMapping.stub(:find_user_by_telegram_username, user) do
      with_topic_lookup do
        RedmineTgChat::TelegramClient.stub(:new, client) do
          RedmineTgChat::InboundHandler.process_update(message('/watch'))
        end
      end
    end

    client.verify
  end

  def test_mapped_conversation_author
    user = Struct.new(:id, :anonymous?).new(12, false)
    TgChatUserMapping.stub(:find_user_by_telegram_username, user) do
      ::TgChatSyncedMessage.stub(:create, true) do
        with_topic_lookup do
          @topic.conversation_active = true
          RedmineTgChat::InboundHandler.process_update(message('hello'))
        end
      end
    end

    assert true
  end

  def test_fallback_conversation_author_when_username_is_not_mapped
    fallback = Struct.new(:id, :anonymous?).new(99, false)
    TgChatUserMapping.stub(:find_user_by_telegram_username, nil) do
      RedmineTgChat::Configuration.stub(:fallback_bot_user, fallback) do
        ::TgChatSyncedMessage.stub(:create, true) do
          with_topic_lookup do
            @topic.conversation_active = true
            RedmineTgChat::InboundHandler.process_update(message('hello'))
          end
        end
      end
    end

    assert true
  end

  def test_echo_loop_suppression
    TgChatIssueTopic.stub(:find_by_topic, @topic) do
      TgChatSyncedMessage.stub(:exists?, true) do
        assert_nil RedmineTgChat::InboundHandler.process_update(message('hello'))
      end
    end
  end

  def test_extracts_photos_documents_media_and_downloads_attachment
    photo_message = message(nil, 'photo' => [{ 'file_id' => 'p1', 'file_size' => 1 }, { 'file_id' => 'p2', 'file_size' => 2 }])
    uploads = RedmineTgChat::InboundHandler.extract_attachments(photo_message)
    assert_equal 'p2', uploads.first[:file_id]

    document_message = message(nil, 'document' => { 'file_id' => 'd1', 'file_name' => 'spec.pdf', 'mime_type' => 'application/pdf' })
    uploads = RedmineTgChat::InboundHandler.extract_attachments(document_message)
    assert_equal 'spec.pdf', uploads.first[:filename]

    client = Minitest::Mock.new
    client.expect :get_file, { 'file_path' => 'documents/spec.pdf' }, ['d1']
    client.expect :download_file, '%PDF-1.4 test'.b, ['documents/spec.pdf']
    attachment_class = Struct.new(:id, :filename) do
      def save!
        true
      end
    end
    attachment = attachment_class.new(99, 'spec.pdf')

    Attachment.stub(:new, attachment) do
      RedmineTgChat::TelegramClient.stub(:new, client) do
        result = RedmineTgChat::InboundHandler.create_attachment(@issue, Struct.new(:id).new(12), uploads.first)
        assert_equal 99, result.id
      end
    end

    client.verify
  end
end
