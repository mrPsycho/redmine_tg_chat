class TgChatCreateTopicJob < ActiveJob::Base
  queue_as :default
  retry_on RedmineTgChat::TelegramClient::ApiError,
           wait: :exponential_backoff, attempts: 10

  def perform(issue_id)
    RedmineTgChat::OutboundSync.sync_new_issue(issue_id)
  end
end
