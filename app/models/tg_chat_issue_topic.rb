class TgChatIssueTopic < ActiveRecord::Base
  belongs_to :issue
  belongs_to :project

  validates :issue_id, presence: true, uniqueness: true
  validates :project_id, presence: true
  validates :chat_id, presence: true
  validates :message_thread_id, presence: true
  validates :conversation_active, inclusion: { in: [true, false] }
  validates :message_thread_id,
            uniqueness: { scope: :chat_id, message: 'has already been mapped for this chat' }

  def self.find_by_topic(chat_id, thread_id)
    find_by(chat_id: chat_id.to_s, message_thread_id: thread_id.to_i)
  end
end
