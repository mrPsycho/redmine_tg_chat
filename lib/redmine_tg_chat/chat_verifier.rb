module RedmineTgChat
  class ChatVerifier
    def initialize(client = TelegramClient.new)
      @client = client
    end

    def verify(chat_id:, auto_create_topics: false)
      chat_id = chat_id.to_s.strip
      return result(chat_id: chat_id, warnings: ['Telegram chat ID is missing.']) if chat_id.blank?

      me = @client.get_me
      bot_id = me['id']
      bot_username = me['username'].to_s.sub(/\A@/, '')
      chat = @client.get_chat(chat_id: chat_id)
      chat_title = chat['title'].presence || chat['username'].presence || chat_id
      chat_type = chat['type'].to_s
      is_forum = chat['is_forum'] == true

      member = @client.get_chat_member(chat_id: chat_id, user_id: bot_id)
      status = member['status'].to_s
      can_manage_topics = member['can_manage_topics'] == true

      warnings = []
      if chat_type != 'supergroup'
        warnings << "Chat #{chat_title} (#{chat_id}) is not a supergroup."
      end
      if status != 'administrator'
        warnings << "Bot @#{bot_username} is #{status.presence || 'unknown'} in #{chat_title}, not an administrator. " \
                    "Add/promote @#{bot_username} under **Administrators**; do not use Permissions/Exceptions."
      end
      if auto_create_topics && is_forum != true
        warnings << "Chat #{chat_title} is not a Forum supergroup. Enable **Topics** (Forum) for this chat."
      end
      if auto_create_topics && status == 'administrator' && can_manage_topics != true
        warnings << "Bot @#{bot_username} is in #{chat_title}, but **Manage Topics** is disabled. " \
                    "Enable it under **Administrators**."
      end

      result(
        chat_id: chat_id,
        bot_username: bot_username,
        bot_id: bot_id,
        chat_title: chat_title,
        title: chat_title,
        chat_type: chat_type,
        type: chat_type,
        is_forum: is_forum,
        member_status: status,
        status: status,
        can_manage_topics: can_manage_topics,
        warnings: warnings
      )
    rescue TelegramClient::ApiError, StandardError => e
      message = if e.respond_to?(:description)
                  e.description
                else
                  TelegramClient.safe_error_message(e)
                end
      result(
        chat_id: chat_id,
        warnings: ["Could not reach Telegram chat #{chat_title || chat_id}: #{message}. " \
                   "Check the chat ID and make sure @#{bot_username.presence || 'the bot'} is in the chat."]
      )
    end

    private

    def result(attributes)
      warnings = attributes.delete(:warnings) || []
      {
        ok: warnings.empty?
      }.merge(attributes).merge(warnings: warnings)
    end
  end
end
