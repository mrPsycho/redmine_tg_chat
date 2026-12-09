class CreateTgChatSyncedMessages < ActiveRecord::Migration[6.1]
  def change
    create_table :tg_chat_synced_messages do |t|
      t.integer :issue_id, null: false
      t.integer :journal_id
      t.integer :attachment_id
      t.string :chat_id, null: false
      t.bigint :message_thread_id
      t.bigint :telegram_message_id
      t.string :direction, null: false

      t.timestamps
    end

    add_index :tg_chat_synced_messages, :issue_id
    add_index :tg_chat_synced_messages, :journal_id
    add_index :tg_chat_synced_messages, :attachment_id
    add_index :tg_chat_synced_messages, :telegram_message_id
  end
end
