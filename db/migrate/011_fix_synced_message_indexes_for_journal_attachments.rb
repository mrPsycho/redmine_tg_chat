class FixSyncedMessageIndexesForJournalAttachments < ActiveRecord::Migration[6.1]
  OLD_JOURNAL_INDEX = 'index_tg_chat_synced_messages_on_issue_direction_journal'.freeze
  NEW_JOURNAL_ATT_INDEX = 'index_tg_chat_synced_messages_on_issue_dir_journal_att'.freeze
  OLD_TG_MSG_INDEX = 'index_tg_chat_synced_messages_on_telegram_message_unique'.freeze
  NEW_CHAT_TG_MSG_ATT_INDEX = 'index_tg_chat_synced_messages_on_chat_tg_msg_att'.freeze

  def up
    remove_index_if_present(:tg_chat_synced_messages, OLD_JOURNAL_INDEX)
    remove_index_if_present(:tg_chat_synced_messages, OLD_TG_MSG_INDEX)

    add_unique_index_unless_present(
      :tg_chat_synced_messages,
      %i[issue_id direction journal_id attachment_id],
      NEW_JOURNAL_ATT_INDEX
    )
    add_unique_index_unless_present(
      :tg_chat_synced_messages,
      %i[chat_id telegram_message_id attachment_id],
      NEW_CHAT_TG_MSG_ATT_INDEX,
      mysql_lengths: { chat_id: 64 }
    )
  end

  def down
    remove_index_if_present(:tg_chat_synced_messages, NEW_JOURNAL_ATT_INDEX)
    remove_index_if_present(:tg_chat_synced_messages, NEW_CHAT_TG_MSG_ATT_INDEX)

    add_unique_index_unless_present(
      :tg_chat_synced_messages,
      %i[issue_id direction journal_id],
      OLD_JOURNAL_INDEX
    )
    add_unique_index_unless_present(
      :tg_chat_synced_messages,
      [:telegram_message_id],
      OLD_TG_MSG_INDEX
    )
  end

  private

  def remove_index_if_present(table, name)
    return unless connection.indexes(table).any? { |index| index.name == name }

    remove_index table, name: name
  end

  def add_unique_index_unless_present(table, columns, name, mysql_lengths: nil)
    return if connection.indexes(table).any? { |index| index.name == name }

    options = { unique: true, name: name }
    options[:length] = mysql_lengths if mysql_lengths && connection.adapter_name.match?(/mysql/i)
    add_index table, columns, **options
  end
end
