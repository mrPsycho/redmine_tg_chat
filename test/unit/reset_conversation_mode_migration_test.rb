require_relative '../test_helper'

class ResetConversationModeMigrationTest < ActiveSupport::TestCase
  def setup
    Setting.delete_all
    TgChatIssueTopic.delete_all
    Setting.plugin_redmine_tg_chat = {}
  end

  def test_up_resets_topics_and_default_without_losing_encrypted_settings
    topic = TgChatIssueTopic.create!(
      issue_id: 5202,
      project_id: 1,
      chat_id: '-100123',
      message_thread_id: 42,
      conversation_active: true
    )
    Setting.create!(name: 'plugin_redmine_tg_chat', value: '{}')
    Setting.plugin_redmine_tg_chat = {
      'default_conversation_active' => '1',
      'bot_token_encrypted' => 'existing-bot-ciphertext',
      'webhook_secret_encrypted' => 'existing-webhook-ciphertext'
    }

    ResetConversationModeToExplicitMarks.new.migrate(:up)

    assert_not topic.reload.conversation_active?
    settings = Setting.plugin_redmine_tg_chat.to_h.stringify_keys
    assert_equal '0', settings['default_conversation_active']
    assert_equal 'existing-bot-ciphertext', settings['bot_token_encrypted']
    assert_equal 'existing-webhook-ciphertext', settings['webhook_secret_encrypted']
  end

  def test_up_is_idempotent
    Setting.create!(name: 'plugin_redmine_tg_chat', value: '{}')
    Setting.plugin_redmine_tg_chat = {
      'default_conversation_active' => '1',
      'bot_token_encrypted' => 'existing-bot-ciphertext'
    }

    migration = ResetConversationModeToExplicitMarks.new
    migration.migrate(:up)
    migration.migrate(:up)

    assert_equal '0', Setting.plugin_redmine_tg_chat['default_conversation_active']
  end

  def test_up_skips_missing_settings_row
    Setting.plugin_redmine_tg_chat = { 'default_conversation_active' => '1' }

    assert_nothing_raised do
      ResetConversationModeToExplicitMarks.new.migrate(:up)
    end

    assert_equal '1', Setting.plugin_redmine_tg_chat['default_conversation_active']
  end
end
