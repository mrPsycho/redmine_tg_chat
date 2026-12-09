class CreateTgChatUserMappings < ActiveRecord::Migration[6.1]
  def change
    create_table :tg_chat_user_mappings do |t|
      t.integer :user_id, null: false
      t.string :telegram_username, null: false

      t.timestamps
    end

    add_index :tg_chat_user_mappings, :user_id, unique: true
    add_index :tg_chat_user_mappings, :telegram_username, unique: true
  end
end
