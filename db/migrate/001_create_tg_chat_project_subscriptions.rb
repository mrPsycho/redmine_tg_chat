class CreateTgChatProjectSubscriptions < ActiveRecord::Migration[6.1]
  def change
    create_table :tg_chat_project_subscriptions do |t|
      t.integer :project_id, null: false
      t.string :chat_id, null: false
      t.boolean :enabled, default: true, null: false
      t.boolean :auto_create_topics, default: true, null: false
      t.boolean :replicate_journals, default: true, null: false

      t.timestamps
    end

    add_index :tg_chat_project_subscriptions, :project_id, unique: true
  end
end
