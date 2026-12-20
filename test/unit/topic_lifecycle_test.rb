require_relative '../test_helper'

class TopicLifecycleTest < ActiveSupport::TestCase
  def test_autodelete_configuration_parsing
    ['', '0', '-5'].each do |value|
      Setting.plugin_redmine_tg_chat = { 'autodelete_closed_topics_days' => value }
      assert_nil RedmineTgChat::Configuration.autodelete_closed_topics_days
    end

    Setting.plugin_redmine_tg_chat = { 'autodelete_closed_topics_days' => '14' }
    assert_equal 14, RedmineTgChat::Configuration.autodelete_closed_topics_days

    Setting.plugin_redmine_tg_chat = { 'autodelete_closed_topics_days' => '99999' }
    assert_equal 3650, RedmineTgChat::Configuration.autodelete_closed_topics_days
  ensure
    Setting.plugin_redmine_tg_chat = {}
  end

  def test_telegram_client_close_reopen_and_delete_methods
    client = RedmineTgChat::TelegramClient.allocate
    calls = []
    client.define_singleton_method(:api_request) do |name, params, read_timeout: nil|
      calls << [name, params, read_timeout]
      { 'ok' => true }
    end

    client.close_forum_topic(chat_id: '-1001', message_thread_id: 100)
    client.reopen_forum_topic(chat_id: '-1001', message_thread_id: 100)
    client.delete_forum_topic(chat_id: '-1001', message_thread_id: 100)

    assert_equal %w[closeForumTopic reopenForumTopic deleteForumTopic], calls.map(&:first)
    assert calls.all? { |_name, _params, read_timeout| read_timeout == 20 }
  end

  def test_telegram_url
    topic = TgChatIssueTopic.new(chat_id: '-1001234567890', message_thread_id: 200)

    assert_equal 'https://t.me/c/1234567890/200', topic.telegram_url
  end

  def test_telegram_url_nil_for_invalid_chat_or_blank_values
    assert_nil TgChatIssueTopic.new(chat_id: '-1234567890', message_thread_id: 200).telegram_url
    assert_nil TgChatIssueTopic.new(chat_id: '1234567890', message_thread_id: 200).telegram_url
    assert_nil TgChatIssueTopic.new(chat_id: '', message_thread_id: 200).telegram_url
    assert_nil TgChatIssueTopic.new(chat_id: '-1001234567890', message_thread_id: nil).telegram_url
  end

  def test_topic_missing_and_not_modified_errors
    missing = RedmineTgChat::TelegramClient::ApiError.new(400, 'Bad Request: message thread not found')
    modified = RedmineTgChat::TelegramClient::ApiError.new(400, 'Bad Request: TOPIC_NOT_MODIFIED')

    assert RedmineTgChat::TopicLifecycle.topic_missing_error?(missing)
    assert RedmineTgChat::TopicLifecycle.topic_not_modified_error?(modified)
  end

  def test_cleanup_disabled_and_recent_topics
    Setting.plugin_redmine_tg_chat = { 'autodelete_closed_topics_days' => '0' }
    assert_equal 0, RedmineTgChat::TopicLifecycle.cleanup_expired_topics!(now: Time.current)

    Setting.plugin_redmine_tg_chat = { 'autodelete_closed_topics_days' => '14' }
    TgChatIssueTopic.where.not(id: nil).delete_all rescue nil
    assert_equal 0, RedmineTgChat::TopicLifecycle.cleanup_expired_topics!(now: Time.current)
  ensure
    Setting.plugin_redmine_tg_chat = {}
  end

  def test_cleanup_marks_missing_telegram_topic_as_deleted
    project = Project.create!(name: 'Cleanup', identifier: 'cleanup')
    issue = Issue.create!(project_id: project.id, subject: 'Closed issue', closed_on: 30.days.ago,
                          status_id: 2)
    topic = TgChatIssueTopic.create!(issue: issue, project: project, chat_id: '-1001',
                                     message_thread_id: 100, conversation_active: true,
                                     closed_at: 30.days.ago)

    client = Object.new
    client.define_singleton_method(:delete_forum_topic) do |_args|
      raise RedmineTgChat::TelegramClient::ApiError.new(400, 'Bad Request: message thread not found')
    end

    Setting.plugin_redmine_tg_chat = { 'autodelete_closed_topics_days' => '14' }
    assert_equal 1, RedmineTgChat::TopicLifecycle.cleanup_expired_topics!(client: client, now: Time.current)
    topic.reload
    assert topic.telegram_deleted_at
    assert_not topic.conversation_active?
  ensure
    Setting.plugin_redmine_tg_chat = {}
  end
end
