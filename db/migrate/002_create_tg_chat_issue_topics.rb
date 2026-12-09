class CreateTgChatIssueTopics < ActiveRecord::Migration[6.1]
  def change
    create_table :tg_chat_issue_topics do |t|
      t.integer :issue_id, null: false
      t.integer :project_id, null: false
      t.string :chat_id, null: false
      t.bigint :message_thread_id, null: false
      t.boolean :conversation_active, default: false, null: false

      t.timestamps
    end

    add_index :tg_chat_issue_topics, :issue_id, unique: true
    add_index :tg_chat_issue_topics, :project_id
    add_index :tg_chat_issue_topics, [:chat_id, :message_thread_id],
              unique: true,
              name: 'index_tg_chat_issue_topics_on_chat_and_thread'
  end
end
