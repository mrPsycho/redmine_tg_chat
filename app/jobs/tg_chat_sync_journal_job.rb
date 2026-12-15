class TgChatSyncJournalJob < ActiveJob::Base
  queue_as :default
  retry_on RedmineTgChat::TelegramClient::ApiError,
           wait: :exponential_backoff, attempts: 10

  def perform(journal_id)
    RedmineTgChat::OutboundSync.sync_journal(journal_id)
  end
end
