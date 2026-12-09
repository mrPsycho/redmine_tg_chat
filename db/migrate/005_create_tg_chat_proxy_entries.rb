class CreateTgChatProxyEntries < ActiveRecord::Migration[6.1]
  def change
    create_table :tg_chat_proxy_entries do |t|
      t.string :proxy_url, null: false
      t.string :source, null: false, default: 'list'
      t.string :status, null: false, default: 'unchecked'
      t.integer :position, null: false, default: 0
      t.integer :failure_count, null: false, default: 0
      t.datetime :last_checked_at
      t.datetime :last_succeeded_at
      t.datetime :last_failed_at
      t.string :last_error
      t.timestamps
    end

    add_index :tg_chat_proxy_entries, :proxy_url, unique: true
    add_index :tg_chat_proxy_entries, :status
    add_index :tg_chat_proxy_entries, :position
  end
end
