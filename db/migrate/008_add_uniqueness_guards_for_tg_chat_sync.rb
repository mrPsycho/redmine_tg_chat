class AddUniquenessGuardsForTgChatSync < ActiveRecord::Migration[6.1]
  def up
    deduplicate_synced_messages(%i[issue_id direction journal_id])
    deduplicate_synced_messages(%i[issue_id direction attachment_id])
    deduplicate_synced_messages([:telegram_message_id])

    add_index_unless_exists(
      :tg_chat_synced_messages,
      %i[issue_id direction journal_id],
      name: 'index_tg_chat_synced_messages_on_issue_direction_journal',
      where: 'journal_id IS NOT NULL'
    )
    add_index_unless_exists(
      :tg_chat_synced_messages,
      %i[issue_id direction attachment_id],
      name: 'index_tg_chat_synced_messages_on_issue_direction_attachment',
      where: 'attachment_id IS NOT NULL'
    )
    add_index_unless_exists(
      :tg_chat_synced_messages,
      :telegram_message_id,
      name: 'index_tg_chat_synced_messages_on_telegram_message_unique',
      unique: true
    )
  end

  def down
    remove_index :tg_chat_synced_messages,
                 name: 'index_tg_chat_synced_messages_on_issue_direction_journal',
                 if_exists: true
    remove_index :tg_chat_synced_messages,
                 name: 'index_tg_chat_synced_messages_on_issue_direction_attachment',
                 if_exists: true
    remove_index :tg_chat_synced_messages,
                 name: 'index_tg_chat_synced_messages_on_telegram_message_unique',
                 if_exists: true
  end

  private

  def deduplicate_synced_messages(columns)
    groups = {}
    execute = connection
    execute.select_all(
      "SELECT id, #{columns.join(', ')} FROM tg_chat_synced_messages"
    ).each do |row|
      key = columns.map { |column| row[column.to_s] }
      next if key.any?(&:nil?)
      (groups[key] ||= []) << row['id'].to_i
    end
    groups.each_value do |ids|
      next unless ids.length > 1
      ids.sort.drop(1).each do |id|
        execute.delete("DELETE FROM tg_chat_synced_messages WHERE id = #{id.to_i}")
      end
    end
  end

  def add_index_unless_exists(table, columns, name:, unique: true, where: nil)
    return if connection.indexes(table).any? { |index| index.name == name }
    options = { name: name, unique: unique }
    options[:where] = where unless connection.adapter_name.match?(/mysql/i)
    add_index table, columns, **options
  end
end
