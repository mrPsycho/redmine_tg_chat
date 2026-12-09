class CreateTgChatProxyScans < ActiveRecord::Migration[6.1]
  def change
    create_table :tg_chat_proxy_scans do |t|
      t.string :status, null: false, default: 'running'
      t.integer :scanned_count, null: false, default: 0
      t.integer :max_candidates, null: false, default: 40
      t.string :found_proxy_url
      t.text :processed_log
      t.string :error_message
      t.datetime :started_at
      t.datetime :finished_at

      t.timestamps
    end

    add_index :tg_chat_proxy_scans, :status
  end
end
