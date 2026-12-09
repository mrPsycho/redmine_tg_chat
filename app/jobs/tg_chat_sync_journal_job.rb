class TgChatSyncJournalJob < ActiveJob::Base
  queue_as :default

  def perform(journal_id)
    RedmineTgChat::OutboundSync.sync_journal(journal_id)
  end
end
