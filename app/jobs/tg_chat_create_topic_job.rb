class TgChatCreateTopicJob < ActiveJob::Base
  queue_as :default
  retry_on StandardError,
           wait: :polynomially_longer, attempts: 12

  def perform(issue_id)
    RedmineTgChat::OutboundSync.sync_new_issue(issue_id)
  end
end
