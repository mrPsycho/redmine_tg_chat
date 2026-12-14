require_relative '../test_helper'

class ChatVerifierTest < ActiveSupport::TestCase
  class FakeClient
    def initialize(me:, chat:, member:, chat_error: nil)
      @me = me
      @chat = chat
      @member = member
      @chat_error = chat_error
    end

    def get_me
      @me
    end

    def get_chat(chat_id:)
      raise @chat_error if @chat_error
      @chat
    end

    def get_chat_member(chat_id:, user_id:)
      @member
    end
  end

  def test_administrator_with_manage_topics_is_ok
    result = verifier(
      chat: { 'title' => 'Ops', 'type' => 'supergroup', 'is_forum' => true },
      member: { 'status' => 'administrator', 'can_manage_topics' => true }
    ).verify(chat_id: '-1001', auto_create_topics: true)

    assert result[:ok]
    assert_equal 'Ops', result[:chat_title]
    assert_equal 'example_bot', result[:bot_username]
  end

  def test_restricted_member_warns_must_be_administrator
    result = verifier(
      chat: { 'title' => 'Ops', 'type' => 'supergroup', 'is_forum' => true },
      member: { 'status' => 'restricted', 'can_manage_topics' => true }
    ).verify(chat_id: '-1001', auto_create_topics: true)

    assert_not result[:ok]
    assert_includes result[:warnings].join(' '), 'not an administrator'
  end

  def test_non_forum_chat_warns_for_topic_creation
    result = verifier(
      chat: { 'title' => 'Ops', 'type' => 'supergroup', 'is_forum' => false },
      member: { 'status' => 'administrator', 'can_manage_topics' => true }
    ).verify(chat_id: '-1001', auto_create_topics: true)

    assert_not result[:ok]
    assert_includes result[:warnings].join(' '), 'not a Forum supergroup'
  end

  def test_unreachable_chat_warns
    error = RedmineTgChat::TelegramClient::ApiError.new(400, 'chat not found')
    result = verifier(
      chat_error: error
    ).verify(chat_id: '-1001', auto_create_topics: true)

    assert_not result[:ok]
    assert_includes result[:warnings].join(' '), 'Could not reach'
  end

  private

  def verifier(chat: nil, member: nil, chat_error: nil)
    RedmineTgChat::ChatVerifier.new(
      FakeClient.new(
        me: { 'id' => 42, 'username' => 'example_bot' },
        chat: chat || {},
        member: member || {},
        chat_error: chat_error
      )
    )
  end
end
