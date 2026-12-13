class TgChatProxyScan < ActiveRecord::Base
  STATUSES = %w[running completed failed].freeze
  STALE_TIMEOUT = 5.minutes

  validates :status, inclusion: { in: STATUSES }

  def processed_entries
    parsed = JSON.parse(processed_log.to_s.presence || '[]')
    parsed.is_a?(Array) ? parsed : []
  rescue JSON::ParserError, TypeError
    []
  end

  def append_processed!(batch_results)
    entries = (batch_results.is_a?(Array) ? batch_results : []).map do |entry|
      entry = entry.with_indifferent_access if entry.respond_to?(:with_indifferent_access)
      entry.merge(
        'proxy_url' => RedmineTgChat::Socks5HTTP.mask_proxy_url(entry['proxy_url'].to_s)
      )
    end
    return if entries.empty?

    combined = processed_entries + entries
    update!(
      processed_log: JSON.generate(combined),
      scanned_count: scanned_count.to_i + entries.length
    )
  end

  def stale_running?
    status == 'running' &&
      (((started_at || updated_at || created_at).present?) &&
       (started_at || updated_at || created_at) < STALE_TIMEOUT.ago)
  end

  def expire_if_stale!
    if stale_running?
      update!(status: 'failed', error_message: 'Proxy scan timed out', finished_at: Time.current)
    end
    self
  end

  def self.latest_active_or_recent
    scan = order(created_at: :desc, id: :desc).first
    scan&.expire_if_stale!
    scan
  end

  def as_status_json
    {
      id: id,
      status: status,
      scanned_count: scanned_count,
      max_candidates: max_candidates,
      found_proxy: found_proxy_url,
      error_message: error_message,
      processed: processed_entries,
      started_at: started_at&.iso8601,
      finished_at: finished_at&.iso8601
    }
  end
end
