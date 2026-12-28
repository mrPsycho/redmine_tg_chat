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
    created_issue = false
    issue = Issue.first
    unless issue
      project = Project.first || Project.create!(name: 'Claim Test Project')
      issue = Issue.create!(project_id: project.id, subject: 'Claim Test Issue')
      created_issue = true
    end
    topic = FakeTopic.new(issue: issue, chat_id: '-1001', message_thread_id: 100)
    key = "test:pending:#{issue.id}:#{SecureRandom.hex(4)}"

    # First-time claim must create row and return claimed = true!
    claimed, row = RedmineTgChat::OutboundSync.claim_sync_row(
      sync_key: key, issue: issue, topic: topic, direction: 'redmine_to_telegram'
    )
    assert claimed
    assert_nil row.telegram_message_id

    # Concurrent second caller while row is fresh (< 2 min) must NOT claim!
    claimed_again, = RedmineTgChat::OutboundSync.claim_sync_row(
      sync_key: key, issue: issue, topic: topic, direction: 'redmine_to_telegram'
    )
    assert_not claimed_again

    # Stale unclaimed row (> 2 min) IS reclaimable AND delivered_outbound_message? is still false!
    assert_not RedmineTgChat::OutboundSync.delivered_outbound_message?(issue_id: issue.id)
    row.update_column(:updated_at, 3.minutes.ago)
    claimed_stale, = RedmineTgChat::OutboundSync.claim_sync_row(
      sync_key: key, issue: issue, topic: topic, direction: 'redmine_to_telegram'
    )
    assert claimed_stale

    # Once telegram_message_id is recorded, delivered_outbound_message? is true and claim is false
    row.update!(telegram_message_id: 555)
    assert RedmineTgChat::OutboundSync.delivered_outbound_message?(issue_id: issue.id)
    claimed_delivered, = RedmineTgChat::OutboundSync.claim_sync_row(
      sync_key: key, issue: issue, topic: topic, direction: 'redmine_to_telegram'
    )
    assert_not claimed_delivered
  ensure
    TgChatSyncedMessage.where(sync_key: key).delete_all if key
    issue.destroy! if created_issue && issue&.persisted?
  end

  def test_real_activerecord_issue_creates_topic_and_sends_initial_message
    project = Project.create!(name: 'AR Sync Project')
    project.define_singleton_method(:module_enabled?) { |_name| true }
    project.define_singleton_method(:identifier) { 'arsync' }
    issue = Issue.create!(project_id: project.id, subject: 'Real AR Issue')
    issue.define_singleton_method(:project) { project }
    issue.define_singleton_method(:attachments) { [] }
    issue.define_singleton_method(:description) { 'Initial body text' }

    subscription = TgChatProjectSubscription.create!(
      project_id: project.id, chat_id: '-100999', enabled: true,
      auto_create_topics: true, replicate_journals: true
    )

    sent_calls = []
    client = Object.new
    client.define_singleton_method(:create_forum_topic) do |chat_id:, name:|
      sent_calls << [:create_forum_topic, chat_id, name]
      { 'message_thread_id' => 777 }
    end
    client.define_singleton_method(:send_message) do |chat_id:, text:, message_thread_id:|
      sent_calls << [:send_message, chat_id, message_thread_id, text]
      { 'message_id' => 888 }
    end

    Issue.stub(:find_by, issue) do
      TgChatProjectSubscription.stub(:for_project, subscription) do
        RedmineTgChat::TelegramClient.stub(:new, client) do
          RedmineTgChat::OutboundSync.sync_new_issue(issue.id)
        end
      end
    end

    assert_equal 2, sent_calls.length
    assert_equal :create_forum_topic, sent_calls[0][0]
    assert_equal :send_message, sent_calls[1][0]
    assert_equal 777, sent_calls[1][2]
    assert_includes sent_calls[1][3], 'Initial body text'

    synced = TgChatSyncedMessage.find_by(sync_key: "out:issue:#{issue.id}")
    assert_not_nil synced
    assert_equal 888, synced.telegram_message_id
  ensure
    TgChatSyncedMessage.where(issue_id: issue.id).delete_all if issue&.id
    TgChatIssueTopic.where(issue_id: issue.id).delete_all if issue&.id
    subscription&.destroy! if subscription&.persisted?
    issue&.destroy! if issue&.persisted?
    project&.destroy! if project&.persisted?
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

  def test_mail_reply_attachment_is_synced_after_journal_text
    project = Project.create!(name: 'Reply Attachment Project', identifier: 'reply-att')
    issue = Issue.create!(project_id: project.id, subject: 'Reply Attachment Issue',
                          description: 'Initial body')

    subscription = TgChatProjectSubscription.create!(
      project_id: project.id, chat_id: '-100reply', enabled: true,
      auto_create_topics: true, replicate_journals: true
    )
    TgChatIssueTopic.create!(issue: issue, project: project, chat_id: '-100reply',
                             message_thread_id: 9100,
                             conversation_active: true)
    journal = Journal.create!(journalized_type: 'Issue', journalized_id: issue.id,
                              user_id: nil, notes: 'Email reply text', created_on: Time.current)

    sent_messages = []
    sent_photos = []
    client = Object.new
    client.define_singleton_method(:send_message) do |chat_id:, text:, message_thread_id:|
      sent_messages << [chat_id, text, message_thread_id]
      { 'message_id' => 9201 }
    end
    client.define_singleton_method(:send_photo) do |chat_id:, file_path:, filename:, content_type:, message_thread_id:|
      sent_photos << [chat_id, file_path, filename, content_type, message_thread_id]
      { 'message_id' => 9202 }
    end

    RedmineTgChat::TelegramClient.stub(:new, client) do
      RedmineTgChat::Formatter.stub(:journal_message, 'Email reply text') do
        RedmineTgChat::OutboundSync.sync_journal(journal.id)
      end
    end

    assert_equal 1, sent_messages.length

    Tempfile.create(['reply', '.png']) do |file|
      file.binmode
      file.write("\x89PNG")
      file.flush
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      attachment = Attachment.create!(container_type: 'Issue', container_id: issue.id,
                                      filename: 'image.png', disk_filename: file.path,
                                      filesize: file.size, content_type: 'image/png',
                                      created_on: Time.current)
      # Issue already has a journal, so AttachmentPatch must not enqueue TgChatCreateTopicJob
      assert_empty ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == TgChatCreateTopicJob }

      JournalDetail.create!(journal_id: journal.id, property: 'attachment',
                            prop_key: attachment.id.to_s, value: 'image.png')
      # JournalDetailPatch must enqueue TgChatSyncJournalJob for the late-attached screenshot
      enqueued = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == TgChatSyncJournalJob }
      assert_equal [journal.id], enqueued.map { |j| j[:args].first }

      RedmineTgChat::TelegramClient.stub(:new, client) do
        RedmineTgChat::Formatter.stub(:journal_message, 'Email reply text') do
          2.times { RedmineTgChat::OutboundSync.sync_journal(journal.id) }
        end
      end

      assert_equal 1, sent_messages.length
      assert_equal 1, sent_photos.length
      assert_equal 'image.png', sent_photos.first[2]
      assert_equal attachment.id,
                   TgChatSyncedMessage.find_by(sync_key: "out:att:#{attachment.id}")&.attachment_id
    end
  ensure
    TgChatSyncedMessage.where(issue_id: issue&.id).delete_all if issue&.id
    TgChatIssueTopic.where(issue_id: issue&.id).delete_all if issue&.id
    TgChatProjectSubscription.where(project_id: project&.id).delete_all if project&.id
    JournalDetail.where(journal_id: journal&.id).delete_all if journal&.id
    Journal.where(journalized_id: issue&.id).delete_all if issue&.id
    Attachment.where(container_type: 'Issue', container_id: issue&.id).delete_all if issue&.id
    issue&.destroy! if issue&.persisted?
    project&.destroy! if project&.persisted?
  end

  def test_mail_issue_attachment_created_after_initial_sync_is_not_duplicated
    project = Project.create!(name: 'Issue Attachment Project', identifier: 'issue-att')
    TgChatProjectSubscription.create!(
      project_id: project.id, chat_id: '-100issue', enabled: true,
      auto_create_topics: true, replicate_journals: true
    )
    issue = Issue.create!(project_id: project.id, subject: 'Issue Attachment',
                          description: 'Initial issue body')

    sent_messages = []
    sent_documents = []
    client = Object.new
    client.define_singleton_method(:create_forum_topic) do |chat_id:, name:|
      { 'message_thread_id' => 9300 }
    end
    client.define_singleton_method(:send_message) do |chat_id:, text:, message_thread_id:|
      sent_messages << [chat_id, text, message_thread_id]
      { 'message_id' => 9301 }
    end
    client.define_singleton_method(:send_document) do |chat_id:, file_path:, filename:, content_type:, message_thread_id:|
      sent_documents << [chat_id, file_path, filename, content_type, message_thread_id]
      { 'message_id' => 9302 }
    end

    RedmineTgChat::TelegramClient.stub(:new, client) do
      RedmineTgChat::Formatter.stub(:issue_message, 'Initial issue body') do
        RedmineTgChat::Formatter.stub(:topic_title, 'Issue Attachment') do
          RedmineTgChat::OutboundSync.sync_new_issue(issue.id)
        end
      end
    end

    assert_equal 1, TgChatIssueTopic.where(issue_id: issue.id).count
    assert_equal 1, sent_messages.length

    Tempfile.create(['initial', '.pdf']) do |file|
      file.write('PDF')
      file.flush
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      attachment = Attachment.create!(container_type: 'Issue', container_id: issue.id,
                                      filename: 'initial.pdf', disk_filename: file.path,
                                      filesize: file.size, content_type: 'application/pdf',
                                      created_on: Time.current)
      enqueued = ActiveJob::Base.queue_adapter.enqueued_jobs.select { |j| j[:job] == TgChatCreateTopicJob }
      assert_equal [issue.id], enqueued.map { |j| j[:args].first }

      RedmineTgChat::TelegramClient.stub(:new, client) do
        2.times { RedmineTgChat::OutboundSync.sync_new_issue(issue.id) }
      end

      assert_equal 1, TgChatIssueTopic.where(issue_id: issue.id).count
      assert_equal 1, sent_messages.length
      assert_equal 1, sent_documents.length
      assert_equal attachment.id,
                   TgChatSyncedMessage.find_by(sync_key: "out:att:#{attachment.id}")&.attachment_id
    end
  ensure
    TgChatSyncedMessage.where(issue_id: issue&.id).delete_all if issue&.id
    TgChatIssueTopic.where(issue_id: issue&.id).delete_all if issue&.id
    Attachment.where(container_type: 'Issue', container_id: issue&.id).delete_all if issue&.id
    TgChatProjectSubscription.where(project_id: project&.id).delete_all if project&.id
    issue&.destroy! if issue&.persisted?
    project&.destroy! if project&.persisted?
  end

  def test_retry_unsynced_catches_attachment_for_synced_journal_text
    project = Project.create!(name: 'Retry Attachment Project', identifier: 'retry-att')
    issue = Issue.create!(project_id: project.id, subject: 'Retry Attachment Issue',
                          description: 'Initial body', created_on: 1.hour.ago)
    subscription = TgChatProjectSubscription.create!(
      project_id: project.id, chat_id: '-100retry', enabled: true,
      auto_create_topics: true, replicate_journals: true
    )
    subscription.update_column(:created_at, 2.days.ago)
    TgChatIssueTopic.create!(issue: issue, project: project, chat_id: '-100retry',
                             message_thread_id: 9400,
                             conversation_active: true)
    TgChatSyncedMessage.create!(issue: issue, chat_id: '-100retry',
                                message_thread_id: 9400, telegram_message_id: 9400,
                                direction: 'redmine_to_telegram', sync_key: "out:issue:#{issue.id}")
    journal = Journal.create!(journalized_type: 'Issue', journalized_id: issue.id,
                              notes: 'Text already sent', created_on: 1.hour.ago)
    TgChatSyncedMessage.create!(issue: issue, journal: journal, chat_id: '-100retry',
                                message_thread_id: 9400, telegram_message_id: 9401,
                                direction: 'redmine_to_telegram', sync_key: "out:journal:#{journal.id}")

    sent_messages = []
    sent_photos = []
    client = Object.new
    client.define_singleton_method(:send_message) do |chat_id:, text:, message_thread_id:|
      sent_messages << [chat_id, text, message_thread_id]
      { 'message_id' => 9402 }
    end
    client.define_singleton_method(:send_photo) do |chat_id:, file_path:, filename:, content_type:, message_thread_id:|
      sent_photos << [chat_id, file_path, filename, content_type, message_thread_id]
      { 'message_id' => 9403 }
    end

    Tempfile.create(['retry', '.png']) do |file|
      file.binmode
      file.write("\x89PNG")
      file.flush
      attachment = Attachment.create!(container_type: 'Issue', container_id: issue.id,
                                      filename: 'retry.png', disk_filename: file.path,
                                      filesize: file.size, content_type: 'image/png',
                                      created_on: Time.current)
      JournalDetail.create!(journal_id: journal.id, property: 'attachment',
                            prop_key: attachment.id.to_s, value: 'retry.png')
      assert_not_nil journal.issue
      assert File.file?(attachment.diskfile)

      RedmineTgChat::TelegramClient.stub(:new, client) do
        RedmineTgChat::Formatter.stub(:journal_message, 'Text already sent') do
          delivered = RedmineTgChat::OutboundSync.retry_unsynced!(since: 1.day.ago,
                                                                  grace_period: 0)
          assert delivered >= 1
        end
      end

      assert_empty sent_messages
      assert_equal 1, sent_photos.length
      assert_not_nil TgChatSyncedMessage.find_by(sync_key: "out:att:#{attachment.id}")
    end
  ensure
    TgChatSyncedMessage.where(issue_id: issue&.id).delete_all if issue&.id
    TgChatIssueTopic.where(issue_id: issue&.id).delete_all if issue&.id
    JournalDetail.where(journal_id: journal&.id).delete_all if journal&.id
    Journal.where(journalized_id: issue&.id).delete_all if issue&.id
    Attachment.where(container_type: 'Issue', container_id: issue&.id).delete_all if issue&.id
    TgChatProjectSubscription.where(project_id: project&.id).delete_all if project&.id
    issue&.destroy! if issue&.persisted?
    project&.destroy! if project&.persisted?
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
