class TgChatCreateTopicJob < ActiveJob::Base
  queue_as :default

  def perform(issue_id)
    RedmineTgChat::OutboundSync.sync_new_issue(issue_id)
  end
end
