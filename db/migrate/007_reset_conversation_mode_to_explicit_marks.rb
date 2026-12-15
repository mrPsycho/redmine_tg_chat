class ResetConversationModeToExplicitMarks < ActiveRecord::Migration[6.1]
  def up
    if table_exists?(:tg_chat_issue_topics) && column_exists?(:tg_chat_issue_topics, :conversation_active)
      execute("UPDATE tg_chat_issue_topics SET conversation_active = #{connection.quoted_false}")
    end

    if defined?(Setting) && table_exists?(:settings) && column_exists?(:settings, :name)
      if Setting.where(name: 'plugin_redmine_tg_chat').exists?
        current = Setting.plugin_redmine_tg_chat.to_h.stringify_keys
        current['default_conversation_active'] = '0'
        Setting.plugin_redmine_tg_chat = current
      end
    end
  end

  def down
  end
end
