class TgChatProjectSubscription < ActiveRecord::Base
  belongs_to :project

  validates :project_id, presence: true, uniqueness: true
  validates :chat_id, presence: true
  validates :enabled, inclusion: { in: [true, false] }
  validates :auto_create_topics, inclusion: { in: [true, false] }
  validates :replicate_journals, inclusion: { in: [true, false] }

  def self.for_project(project)
    find_by(project_id: project.respond_to?(:id) ? project.id : project)
  end
end
