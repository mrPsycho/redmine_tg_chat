class TgChatFindProxyJob < ActiveJob::Base
  queue_as :default

  def perform(scan_id)
    return unless TgChatProxyScan.table_exists?

    scan = TgChatProxyScan.find_by(id: scan_id)
    return unless scan&.status == 'running'

    winner = RedmineTgChat::ProxyRotator.new.find_working_proxy!(
      force_rotate: true,
      on_batch: ->(batch_results) { scan.append_processed!(batch_results) }
    )

    if winner
      scan.update!(
        status: 'completed',
        found_proxy_url: RedmineTgChat::Socks5HTTP.mask_proxy_url(winner.proxy_url),
        finished_at: Time.current
      )
    else
      scan.update!(
        status: 'failed',
        error_message: 'No working proxy found in this scan',
        finished_at: Time.current
      )
    end
  rescue StandardError => e
    scan&.update!(
      status: 'failed',
      error_message: RedmineTgChat::TelegramClient.safe_error_message(e),
      finished_at: Time.current
    )
  end
end
