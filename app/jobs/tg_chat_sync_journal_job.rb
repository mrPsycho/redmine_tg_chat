class TgChatSyncJournalJob < ActiveJob::Base
  queue_as :default
  retry_on StandardError,
           wait: :polynomially_longer, attempts: 12

  def perform(journal_id)
    RedmineTgChat::OutboundSync.sync_journal(journal_id)
  end
end
