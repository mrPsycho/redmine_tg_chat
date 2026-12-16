class TgChatSyncedMessage < ActiveRecord::Base
  DIRECTIONS = %w[redmine_to_telegram telegram_to_redmine].freeze

  belongs_to :issue
  belongs_to :journal, optional: true
  belongs_to :attachment, optional: true

  validates :issue_id, presence: true
  validates :chat_id, presence: true
  validates :direction, presence: true, inclusion: { in: DIRECTIONS }
  validates :sync_key, uniqueness: true, allow_nil: true
end
