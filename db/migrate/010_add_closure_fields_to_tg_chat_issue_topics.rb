class AddClosureFieldsToTgChatIssueTopics < ActiveRecord::Migration[6.1]
  def up
    add_column :tg_chat_issue_topics, :closed_at, :datetime, null: true unless column_exists?(:tg_chat_issue_topics, :closed_at)
    add_column :tg_chat_issue_topics, :telegram_deleted_at, :datetime, null: true unless column_exists?(:tg_chat_issue_topics, :telegram_deleted_at)

    unless index_exists?(:tg_chat_issue_topics, [:closed_at, :telegram_deleted_at], name: 'index_tg_chat_issue_topics_on_closure')
      add_index :tg_chat_issue_topics, [:closed_at, :telegram_deleted_at],
                name: 'index_tg_chat_issue_topics_on_closure'
    end

    if connection.table_exists?(:issues) && connection.table_exists?(:issue_statuses) &&
       connection.column_exists?(:issues, :status_id) && connection.column_exists?(:issue_statuses, :is_closed)
      has_closed_on = connection.column_exists?(:issues, :closed_on)
      has_updated_on = connection.column_exists?(:issues, :updated_on)
      selected_columns = ['t.id']
      selected_columns << 'i.closed_on' if has_closed_on
      selected_columns << 'i.updated_on' if has_updated_on
      rows = connection.select_all(
        "SELECT #{selected_columns.join(', ')} " \
        "FROM tg_chat_issue_topics t " \
        "INNER JOIN issues i ON i.id = t.issue_id " \
        "INNER JOIN issue_statuses s ON s.id = i.status_id " \
        "WHERE s.is_closed = #{connection.quoted_true} AND t.closed_at IS NULL"
      ).to_a

      rows.each do |row|
        closed_time = if has_closed_on && row['closed_on'].present?
                        row['closed_on']
                      elsif has_updated_on && row['updated_on'].present?
                        row['updated_on']
                      else
                        Time.current
                      end
        connection.update(
          "UPDATE tg_chat_issue_topics SET closed_at = #{connection.quote(closed_time)}, " \
          "updated_at = #{connection.quote(Time.current)} WHERE id = #{row['id'].to_i}"
        )
      end
    end
  end

  def down
    remove_index :tg_chat_issue_topics, name: 'index_tg_chat_issue_topics_on_closure', if_exists: true
    remove_column :tg_chat_issue_topics, :telegram_deleted_at, if_exists: true
    remove_column :tg_chat_issue_topics, :closed_at, if_exists: true
  end
end
