require_relative '../test_helper'

class OutboundSyncTest < ActiveSupport::TestCase
  FakeIssue = Struct.new(:id, :project, :attachments, keyword_init: true)
  FakeProject = Struct.new(:id, keyword_init: true)
  FakeTopic = Struct.new(:issue, :chat_id, :message_thread_id, keyword_init: true)
  FakeSubscription = Struct.new(:chat_id, :enabled, :auto_create_topics, :replicate_journals, keyword_init: true) do
    def enabled?
      enabled
    end

    def auto_create_topics?
      auto_create_topics
    end

    def replicate_journals?
      replicate_journals
    end
  end

  def setup
    @project = FakeProject.new(id: 3)
    @issue = FakeIssue.new(id: 42, project: @project, attachments: [])
  end

  def test_pending_sync_key_claim_skips_active_row_and_claims_stale_row
    issue = Issue.first
    skip 'No issue fixture available' unless issue
    topic = FakeTopic.new(issue: issue, chat_id: '-1001', message_thread_id: 100)
    key = "test:pending:#{issue.id}:#{SecureRandom.hex(4)}"

    row = TgChatSyncedMessage.create!(
      issue: issue, chat_id: topic.chat_id, direction: 'redmine_to_telegram',
      sync_key: key, telegram_message_id: nil
    )
    row.update_column(:updated_at, 1.minute.ago)
    claimed, = RedmineTgChat::OutboundSync.claim_sync_row(
      sync_key: key, issue: issue, topic: topic, direction: 'redmine_to_telegram'
    )
    assert_not claimed

    row.update_column(:updated_at, 3.minutes.ago)
    claimed, = RedmineTgChat::OutboundSync.claim_sync_row(
      sync_key: key, issue: issue, topic: topic, direction: 'redmine_to_telegram'
    )
    assert claimed
  ensure
    TgChatSyncedMessage.where(sync_key: key).delete_all if key
  end

  def test_new_issue_creates_topic_first_message_and_initial_attachment
    attachment = Struct.new(:id, :diskfile, :filename, :content_type, :filesize, :image?) do
      def image?
        false
      end

      def diskfile
        '/tmp/spec.pdf'
      end
    end.new(99, '/tmp/spec.pdf', 'spec.pdf', 'application/pdf', 12, false)

    @issue.attachments = [attachment]
    subscription = FakeSubscription.new(chat_id: '-1001', enabled: true,
                                        auto_create_topics: true, replicate_journals: true)

    client = Minitest::Mock.new
    client.expect :create_forum_topic, { 'message_thread_id' => 100 }, [chat_id: '-1001', name: 'x' * 128]
    client.expect :send_message, { 'message_id' => 501 }, [chat_id: '-1001', text: 'x', message_thread_id: 100]
    client.expect :send_document, { 'message_id' => 502 }, [chat_id: '-1001', file_path: '/tmp/spec.pdf', filename: 'spec.pdf', content_type: 'application/pdf', message_thread_id: 100]

    Issue.stub(:find_by, @issue) do
      ::TgChatProjectSubscription.stub(:for_project, subscription) do
        ::TgChatIssueTopic.stub(:exists?, false) do
          ::TgChatIssueTopic.stub(:find_by, nil) do
            ::TgChatIssueTopic.stub(:create!, FakeTopic.new(issue: @issue, chat_id: '-1001', message_thread_id: 100)) do
              ::TgChatSyncedMessage.stub(:exists?, false) do
                ::TgChatSyncedMessage.stub(:create, true) do
                  @issue.define_singleton_method(:subject) { 'x' * 140 }
                  @issue.define_singleton_method(:id) { 42 }
                  @project.define_singleton_method(:module_enabled?) { |_name| true }
                  RedmineTgChat::Formatter.stub(:topic_title, 'x' * 128) do
                    RedmineTgChat::Formatter.stub(:issue_message, 'x') do
                      RedmineTgChat::TelegramClient.stub(:new, client) do
                        File.stub(:file?, true) do
                          RedmineTgChat::OutboundSync.sync_new_issue(42)
                        end
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end

    client.verify
  end

  def test_journal_replicates_note_changes_and_attachment
    detail = Struct.new(:property, :prop_key).new('attachment', '99')
    journal = Struct.new(:issue, :private_notes?, :journalized_type, :id, :details, keyword_init: true).new(
      issue: @issue,
      private_notes?: false,
      journalized_type: 'Issue',
      id: 12,
      details: [detail]
    )
    topic = FakeTopic.new(issue: @issue, chat_id: '-1001', message_thread_id: 100)
    subscription = FakeSubscription.new(chat_id: '-1001', enabled: true,
                                        auto_create_topics: true, replicate_journals: true)

    attachment = Struct.new(:id, :diskfile, :filename, :content_type, :filesize) do
      def image?
        false
      end
    end.new(99, '/tmp/spec.pdf', 'spec.pdf', 'application/pdf', 12)

    details_relation = Struct.new(:detail) do
      def where(*)
        self
      end

      def find_each
        yield detail
      end
    end.new(detail)

    journal.details = details_relation
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 601 }, [chat_id: '-1001', text: 'journal', message_thread_id: 100]
    client.expect :send_document, { 'message_id' => 602 }, [chat_id: '-1001', file_path: '/tmp/spec.pdf', filename: 'spec.pdf', content_type: 'application/pdf', message_thread_id: 100]

    Journal.stub(:find_by, journal) do
      ::TgChatProjectSubscription.stub(:for_project, subscription) do
        ::TgChatIssueTopic.stub(:find_by, topic) do
          ::TgChatSyncedMessage.stub(:exists?, false) do
            ::TgChatSyncedMessage.stub(:create, true) do
              ::Attachment.stub(:find_by, attachment) do
                RedmineTgChat::Formatter.stub(:journal_message, 'journal') do
                  RedmineTgChat::TelegramClient.stub(:new, client) do
                    File.stub(:file?, true) do
                      RedmineTgChat::OutboundSync.sync_journal(12)
                    end
                  end
                end
              end
            end
          end
        end
      end
    end

    client.verify
  end

  def test_private_notes_and_already_synced_journals_are_skipped
    private_journal = Struct.new(:private_notes?, :journalized_type).new(true, 'Issue')
    Journal.stub(:find_by, private_journal) do
      assert_nil RedmineTgChat::OutboundSync.sync_journal(12)
    end

    journal = Struct.new(:issue, :private_notes?, :journalized_type, :id).new(
      @issue, false, 'Issue', 13
    )
    topic = FakeTopic.new(issue: @issue, chat_id: '-1001', message_thread_id: 100)
    subscription = FakeSubscription.new(chat_id: '-1001', enabled: true,
                                        auto_create_topics: true, replicate_journals: true)

    Journal.stub(:find_by, journal) do
      ::TgChatProjectSubscription.stub(:for_project, subscription) do
        ::TgChatIssueTopic.stub(:find_by, topic) do
          ::TgChatSyncedMessage.stub(:exists?, true) do
            assert_nil RedmineTgChat::OutboundSync.sync_journal(13)
          end
        end
      end
    end
  end

  def test_new_issue_sync_is_skipped_for_existing_topic
    subscription = FakeSubscription.new(chat_id: '-1001', enabled: true,
                                        auto_create_topics: true, replicate_journals: true)
    @project.define_singleton_method(:module_enabled?) { |_name| true }
    topic = FakeTopic.new(issue: @issue, chat_id: '-1001', message_thread_id: 100)

    Issue.stub(:find_by, @issue) do
      ::TgChatProjectSubscription.stub(:for_project, subscription) do
        ::TgChatIssueTopic.stub(:find_by, topic) do
          ::TgChatSyncedMessage.stub(:exists?, true) do
            RedmineTgChat::TelegramClient.stub(:new, Object.new) do
          assert_nil RedmineTgChat::OutboundSync.sync_new_issue(42)
            end
          end
        end
      end
    end
  end

  def test_existing_topic_resumes_unsent_initial_message_without_duplicate_topic
    subscription = FakeSubscription.new(chat_id: '-1001', enabled: true,
                                        auto_create_topics: true, replicate_journals: true)
    topic = FakeTopic.new(issue: @issue, chat_id: '-1001', message_thread_id: 100)
    @project.define_singleton_method(:module_enabled?) { |_name| true }
    client = Minitest::Mock.new
    client.expect :send_message, { 'message_id' => 701 },
                  [chat_id: '-1001', text: 'initial', message_thread_id: 100]

    Issue.stub(:find_by, @issue) do
      ::TgChatProjectSubscription.stub(:for_project, subscription) do
        ::TgChatIssueTopic.stub(:find_by, topic) do
          ::TgChatSyncedMessage.stub(:exists?, false) do
            ::TgChatSyncedMessage.stub(:create, true) do
              RedmineTgChat::Formatter.stub(:issue_message, 'initial') do
                RedmineTgChat::TelegramClient.stub(:new, client) do
                  RedmineTgChat::OutboundSync.sync_new_issue(42)
                end
              end
            end
          end
        end
      end
    end

    client.verify
  end

  def test_journal_sync_raises_retryable_api_error_until_job_retries
    journal = Struct.new(:issue, :private_notes?, :journalized_type, :id, :details, keyword_init: true).new(
      issue: @issue,
      private_notes?: false,
      journalized_type: 'Issue',
      id: 14,
      details: []
    )
    journal.define_singleton_method(:details) do
      Object.new.tap do |relation|
        relation.define_singleton_method(:where) { |_args| relation }
        relation.define_singleton_method(:find_each) { |_args = nil| nil }
      end
    end
    topic = FakeTopic.new(issue: @issue, chat_id: '-1001', message_thread_id: 100)
    subscription = FakeSubscription.new(chat_id: '-1001', enabled: true,
                                        auto_create_topics: true, replicate_journals: true)
    client = Object.new
    client.define_singleton_method(:send_message) do |_args|
      raise RedmineTgChat::TelegramClient::ApiError.new(0, 'Proxy transport failed', retryable: true)
    end

    Journal.stub(:find_by, journal) do
      ::TgChatProjectSubscription.stub(:for_project, subscription) do
        ::TgChatIssueTopic.stub(:find_by, topic) do
          ::TgChatSyncedMessage.stub(:exists?, false) do
            RedmineTgChat::Formatter.stub(:journal_message, 'journal') do
              RedmineTgChat::TelegramClient.stub(:new, client) do
                assert_raises(RedmineTgChat::TelegramClient::ApiError) do
                  RedmineTgChat::OutboundSync.sync_journal(14)
                end
              end
            end
          end
        end
      end
    end
  end

  def test_topic_permission_error_is_logged_with_admin_action
    subscription = FakeSubscription.new(chat_id: '-1001', enabled: true,
                                        auto_create_topics: true, replicate_journals: true)
    @project.define_singleton_method(:module_enabled?) { |_name| true }
    client = Object.new
    client.define_singleton_method(:create_forum_topic) do |_args|
      raise RedmineTgChat::TelegramClient::ApiError.new(
        400,
        'Bad Request: not enough rights to create a topic'
      )
    end
    log_message = nil
    logger = Object.new
    logger.define_singleton_method(:error) { |message| log_message = message }

    Issue.stub(:find_by, @issue) do
      ::TgChatProjectSubscription.stub(:for_project, subscription) do
        ::TgChatIssueTopic.stub(:exists?, false) do
          ::TgChatIssueTopic.stub(:find_by, nil) do
            RedmineTgChat::Formatter.stub(:topic_title, 'Test topic') do
              RedmineTgChat::TelegramClient.stub(:new, client) do
                Rails.stub(:logger, logger) do
                  assert_nil RedmineTgChat::OutboundSync.sync_new_issue(42)
                end
              end
            end
          end
        end
      end
    end

    assert_includes log_message, 'Ensure the bot is an administrator'
    assert_includes log_message, 'Manage Topics'
  end

  def test_subject_change_edits_existing_forum_topic
    detail = Struct.new(:property, :prop_key).new('attr', 'subject')
    journal = Struct.new(:issue, :private_notes?, :journalized_type, :id, :details, keyword_init: true).new(
      issue: @issue,
      private_notes?: false,
      journalized_type: 'Issue',
      id: 15,
      details: [detail]
    )
    topic = FakeTopic.new(issue: @issue, chat_id: '-1001', message_thread_id: 100)
    subscription = FakeSubscription.new(chat_id: '-1001', enabled: true,
                                        auto_create_topics: true, replicate_journals: true)
    client = Minitest::Mock.new
    client.expect :edit_forum_topic, true,
                  [chat_id: '-1001', message_thread_id: 100, name: 'demo/42: New title']
    client.expect :send_message, { 'message_id' => 801 },
                  [chat_id: '-1001', text: 'journal', message_thread_id: 100]

    @issue.define_singleton_method(:subject) { 'New title' }
    @project.define_singleton_method(:identifier) { 'demo' }

    Journal.stub(:find_by, journal) do
      ::TgChatProjectSubscription.stub(:for_project, subscription) do
        ::TgChatIssueTopic.stub(:find_by, topic) do
          ::TgChatSyncedMessage.stub(:exists?, false) do
            ::TgChatSyncedMessage.stub(:create, true) do
              RedmineTgChat::Formatter.stub(:journal_message, 'journal') do
                RedmineTgChat::TelegramClient.stub(:new, client) do
                  RedmineTgChat::OutboundSync.sync_journal(15)
                end
              end
            end
          end
        end
      end
    end

    client.verify
  end

  def test_topic_not_modified_is_ignored
    detail = Struct.new(:property, :prop_key).new('attr', 'subject')
    journal = Struct.new(:issue, :private_notes?, :journalized_type, :id, :details, keyword_init: true).new(
      issue: @issue,
      private_notes?: false,
      journalized_type: 'Issue',
      id: 16,
      details: [detail]
    )
    topic = FakeTopic.new(issue: @issue, chat_id: '-1001', message_thread_id: 100)
    subscription = FakeSubscription.new(chat_id: '-1001', enabled: true,
                                        auto_create_topics: true, replicate_journals: true)
    @issue.define_singleton_method(:subject) { 'New title' }
    client = Object.new
    client.define_singleton_method(:edit_forum_topic) do |_args|
      raise RedmineTgChat::TelegramClient::ApiError.new(400, 'Bad Request: TOPIC_NOT_MODIFIED')
    end
    client.define_singleton_method(:send_message) { |_args| { 'message_id' => 802 } }

    Journal.stub(:find_by, journal) do
      ::TgChatProjectSubscription.stub(:for_project, subscription) do
        ::TgChatIssueTopic.stub(:find_by, topic) do
          ::TgChatSyncedMessage.stub(:exists?, false) do
            ::TgChatSyncedMessage.stub(:create, true) do
              RedmineTgChat::Formatter.stub(:journal_message, 'journal') do
                RedmineTgChat::TelegramClient.stub(:new, client) do
                  assert_nothing_raised do
                    RedmineTgChat::OutboundSync.sync_journal(16)
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
