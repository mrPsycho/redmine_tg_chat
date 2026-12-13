class TgChatFindProxyJob < ActiveJob::Base
  queue_as :default

  def perform(scan_id, encrypted_bot_token_or_overrides = nil, legacy_overrides = {})
    if encrypted_bot_token_or_overrides.is_a?(Hash)
      overrides = normalize_overrides(encrypted_bot_token_or_overrides)
      encrypted_bot_token = overrides['bot_token_encrypted']
    else
      overrides = normalize_overrides(legacy_overrides)
      encrypted_bot_token = encrypted_bot_token_or_overrides
    end

    scan = find_scan(scan_id)
    return unless scan&.status == 'running'

    bot_token = decrypt_transient_token(encrypted_bot_token)
    rotator = RedmineTgChat::ProxyRotator.new(
      bot_token: bot_token,
      proxy_list_urls: overrides['proxy_list_urls'],
      proxy_probe_timeout: overrides['proxy_probe_timeout'],
      proxy_max_candidates: overrides['proxy_max_candidates_per_scan']
    )
    winner = rotator.find_working_proxy!(
      force_rotate: true,
      on_batch: ->(batch_results) do
        scan.append_processed!(batch_results)
        working = batch_results.find { |entry| entry['status'] == 'ok' }
        if working
          proxy_url = RedmineTgChat::Socks5HTTP.mask_proxy_url(working['proxy_url'].to_s)
          if proxy_url
            if scan.respond_to?(:update!)
              scan.update!(found_proxy_url: proxy_url) if scan.respond_to?(:found_proxy_url)
            elsif scan.respond_to?(:mark_found!)
              scan.mark_found!(proxy_url)
            end
          end
        end
      end
    )

    if winner
      proxy_url = winner.respond_to?(:proxy_url) ? winner.proxy_url : winner.to_s
      masked = RedmineTgChat::Socks5HTTP.mask_proxy_url(proxy_url)
      if scan.respond_to?(:update!)
        scan.update!(status: 'completed', found_proxy_url: masked, finished_at: Time.current)
      else
        scan.mark_succeeded!(masked)
      end
    else
      mark_failed(scan, rotator.last_scan_error || 'No working proxy found in this scan')
    end
  rescue StandardError => e
    mark_failed(scan, RedmineTgChat::TelegramClient.safe_error_message(e)) if scan
  end

  private

  def normalize_overrides(overrides)
    normalized = (overrides || {}).to_h.transform_keys(&:to_s)
    unless normalized.key?('proxy_max_candidates_per_scan')
      normalized['proxy_max_candidates_per_scan'] =
        normalized.delete('proxy_scan_max_candidates')
    end
    normalized
  end

  def find_scan(scan_id)
    if TgChatProxyScan.table_exists?
      TgChatProxyScan.find_by(id: scan_id)
    else
      RedmineTgChat::InMemoryProxyScanStore.find(scan_id)
    end
  end

  def decrypt_transient_token(encrypted_bot_token)
    unless encrypted_bot_token.blank?
      plaintext = RedmineTgChat::SecretStore.decrypt(encrypted_bot_token)
      return plaintext if plaintext.present?
    end
    RedmineTgChat::Configuration.bot_token
  end

  def mark_failed(scan, message)
    if scan.respond_to?(:update!)
      scan.update!(status: 'failed', error_message: message, finished_at: Time.current)
    else
      scan.mark_failed!(message)
    end
  end
end
