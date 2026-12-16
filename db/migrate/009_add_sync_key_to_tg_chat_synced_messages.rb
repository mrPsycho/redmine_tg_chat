class AddSyncKeyToTgChatSyncedMessages < ActiveRecord::Migration[6.1]
  def up
    add_column :tg_chat_synced_messages, :sync_key, :string, limit: 191

    base_groups = connection.select_all(
      "SELECT issue_id, id FROM tg_chat_synced_messages " \
      "WHERE direction = 'redmine_to_telegram' AND journal_id IS NULL AND attachment_id IS NULL " \
      "ORDER BY issue_id, id"
    ).to_a.group_by { |row| row['issue_id'].to_i }
    base_groups.each_value do |rows|
      rows.drop(1).each do |row|
        connection.delete("DELETE FROM tg_chat_synced_messages WHERE id = #{row['id'].to_i}")
      end
    end

    connection.select_all(
      'SELECT id, issue_id, direction, journal_id, attachment_id, chat_id, telegram_message_id ' \
      'FROM tg_chat_synced_messages'
    ).each do |row|
      sync_key =
        if row['direction'] == 'redmine_to_telegram'
          if row['attachment_id'].present?
            "out:att:#{row['attachment_id']}:j:#{row['journal_id'].presence || 0}"
          elsif row['journal_id'].present?
            "out:journal:#{row['journal_id']}"
          else
            "out:issue:#{row['issue_id']}"
          end
        else
          "in:#{row['chat_id']}:#{row['telegram_message_id'].presence || 0}:att:#{row['attachment_id'].presence || 0}"
        end
      connection.update(
        "UPDATE tg_chat_synced_messages SET sync_key = " \
        "#{connection.quote(sync_key)} WHERE id = #{row['id'].to_i}"
      )
    end

    deduplicate_by_sync_key
    add_index :tg_chat_synced_messages, :sync_key, unique: true,
              name: 'index_tg_chat_synced_messages_on_sync_key'
  end

  def down
    remove_index :tg_chat_synced_messages,
                 name: 'index_tg_chat_synced_messages_on_sync_key',
                 if_exists: true
    remove_column :tg_chat_synced_messages, :sync_key
  end

  private

  def deduplicate_by_sync_key
    rows = connection.select_all(
      'SELECT id, sync_key FROM tg_chat_synced_messages ' \
      'WHERE sync_key IS NOT NULL ORDER BY sync_key, id'
    ).to_a
    keep = {}
    rows.each do |row|
      key = row['sync_key']
      if keep.key?(key)
        connection.delete("DELETE FROM tg_chat_synced_messages WHERE id = #{row['id'].to_i}")
      else
        keep[key] = row['id']
      end
    end
  end
end
