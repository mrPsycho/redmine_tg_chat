require 'json'
require 'net/http'
require 'openssl'
require 'thread'
require 'uri'

module RedmineTgChat
  class ProxyRotator
    def initialize(api_base_url: nil, bot_token: nil)
      @api_base_url = (api_base_url || RedmineTgChat::Configuration.api_base_url).to_s.sub(%r{/+\z}, '')
      @bot_token = (bot_token.nil? ? RedmineTgChat::Configuration.bot_token : bot_token).to_s
    end

    def refresh_lists!
      fetched_sources = 0
      discovered = {}

      RedmineTgChat::Configuration.proxy_list_urls.each do |source_url|
        body = fetch_url(source_url)
        next if body.nil?

        fetched_sources += 1
        parse_proxy_list(body, source_url).each do |proxy_url|
          discovered[proxy_url] ||= source_url
        end
      rescue StandardError
        next
      end

      added = 0
      if TgChatProxyEntry.table_exists?
        next_position = (TgChatProxyEntry.maximum(:position).to_i + 1)
        discovered.each do |proxy_url, source_url|
          entry = TgChatProxyEntry.find_or_initialize_by(proxy_url: proxy_url)
          if entry.new_record?
            entry.source = infer_source_name(source_url)
            entry.status = 'unchecked'
            entry.position = next_position
            next_position += 1
            entry.save!
            added += 1
          end
        end

        stale_time = 1.hour.ago
        TgChatProxyEntry.failed_entries.where('last_failed_at IS NULL OR last_failed_at < ?', stale_time)
                           .update_all(status: 'unchecked', updated_at: Time.current)

        fetched_urls = discovered.keys
        TgChatProxyEntry.where.not(proxy_url: fetched_urls).where.not(status: 'active').delete_all if fetched_urls.any?
      end

      { fetched_sources: fetched_sources, added: added, total: TgChatProxyEntry.table_exists? ? TgChatProxyEntry.count : 0 }
    end

    def parse_proxy_list(body, source_url)
      inferred_scheme = inferred_scheme_for(source_url)

      body.to_s.each_line.filter_map do |raw_line|
        line = raw_line.to_s.strip
        line = line.split('#', 2).first.to_s.strip
        next if line.blank?

        if line.include?('://')
          uri = URI.parse(line)
          scheme = uri.scheme.to_s.downcase
          next unless %w[http https socks5 socks5h].include?(scheme)

          scheme = 'socks5h' if scheme == 'socks5'
          uri.scheme = scheme
          uri.to_s
        else
          next unless %r{\A[^\s:/]+:\d+\z}.match?(line)
          next unless inferred_scheme

          "#{inferred_scheme}://#{line}"
        end
      rescue URI::InvalidURIError
        nil
      end.uniq
    end

    def current_proxy_url
      TgChatProxyEntry.table_exists? ? TgChatProxyEntry.active_entry&.proxy_url : nil
    end

    def proxy_transport_error?(error)
      transport_classes = [
        Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET,
        Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EPIPE, Errno::ETIMEDOUT,
        IOError, EOFError, SocketError, OpenSSL::SSL::SSLError,
        Net::HTTPClientException, Net::HTTPFatalError, Net::HTTPBadResponse, Net::HTTPError,
        RedmineTgChat::Socks5HTTP::ProxyError
      ]

      return true if transport_classes.any? { |klass| error.is_a?(klass) }

      if error.is_a?(RedmineTgChat::TelegramClient::ApiError)
        return true if error.error_code.to_i == 0
        return true if error.description.to_s == 'Invalid JSON response from Telegram'

        return false
      end

      false
    end

    def execute_with_rotation
      raise ArgumentError, 'A proxy rotation block is required' unless block_given?

      active = TgChatProxyEntry.table_exists? ? TgChatProxyEntry.active_entry : nil
      if active
        begin
          result = yield active.proxy_url
          now = Time.current
          active.update_columns(last_checked_at: now, last_succeeded_at: now, last_error: nil)
          return result
        rescue StandardError => e
          if proxy_transport_error?(e)
            mark_failed(active, e)
          else
            now = Time.current
            active.update_columns(last_checked_at: now, last_succeeded_at: now, last_error: nil)
            raise
          end
        end
      end

      winner = find_working_proxy!
      raise TelegramClient::ApiError.new(0, 'No working proxy found in rotation pool') unless winner

      begin
        result = yield winner.proxy_url
        winner.update_columns(last_checked_at: Time.current, last_succeeded_at: Time.current, last_error: nil)
        result
      rescue StandardError => e
        if proxy_transport_error?(e)
          mark_failed(winner, e)
          raise TelegramClient::ApiError.new(0, "Proxy transport failed: #{safe_error_text(e)}")
        end
        raise
      end
    end

    def find_working_proxy!(force_rotate: false, on_batch: nil)
      refresh_lists! if TgChatProxyEntry.table_exists? && TgChatProxyEntry.count.zero?
      return nil unless TgChatProxyEntry.table_exists?

      if force_rotate
        TgChatProxyEntry.active_entries.update_all(status: 'unchecked', updated_at: Time.current)
      end

      stale = 15.minutes.ago
      if TgChatProxyEntry.maximum(:updated_at).present? && TgChatProxyEntry.maximum(:updated_at) < stale
        refresh_lists!
      end

      scanned = 0
      while scanned < Configuration.proxy_max_candidates_per_scan
        candidates = TgChatProxyEntry.unchecked_entries.ordered_candidates.limit(8).to_a
        if candidates.empty?
          candidates = TgChatProxyEntry.failed_entries.ordered_candidates.limit(8).to_a
          candidates.each { |entry| entry.update_columns(status: 'unchecked', updated_at: Time.current) }
        end
        break if candidates.empty?

        batch_limit = [8, Configuration.proxy_max_candidates_per_scan - scanned].min
        candidates = candidates.first(batch_limit)
        results = probe_batch(candidates)
        scanned += candidates.length

        batch_results = candidates.zip(results).map do |entry, result|
          {
            'proxy_url' => RedmineTgChat::Socks5HTTP.mask_proxy_url(entry.proxy_url),
            'status' => result[:success] ? 'ok' : 'failed',
            'error' => result[:success] ? nil : safe_error_text(result[:error]),
            'duration_ms' => result[:duration_ms]
          }
        end
        on_batch.call(batch_results) if on_batch

        fastest = nil
        candidates.zip(results).each do |entry, result|
          if result[:success]
            fastest ||= [entry, result]
          else
            mark_failed(entry, result[:error])
          end
        end

        if fastest
          winner = fastest.first
          TgChatProxyEntry.active_entries.where.not(id: winner.id).update_all(status: 'unchecked', updated_at: Time.current)
          winner.update_columns(status: 'active', last_checked_at: Time.current,
                                last_succeeded_at: Time.current, failure_count: winner.failure_count,
                                last_error: nil, updated_at: Time.current)
          return winner
        end
      end

      nil
    end

    def probe_proxy(proxy_url)
      uri = URI.parse("#{@api_base_url}/")
      base_path = uri.path.to_s.sub(%r{/+\z}, '')
      uri.path = if @bot_token.present?
                   "#{base_path}/bot#{@bot_token}/getMe"
                 else
                   "#{base_path}/"
                 end

      http = RedmineTgChat::Socks5HTTP.build_http(
        uri,
        proxy_url: proxy_url,
        open_timeout: Configuration.proxy_probe_timeout,
        read_timeout: Configuration.proxy_probe_timeout
      )
      response = http.get(uri.request_uri)

      if @bot_token.present?
        payload = JSON.parse(response.body)
        return false unless payload.is_a?(Hash) && payload['ok'] == true
      end

      response.is_a?(Net::HTTPSuccess)
    end

    def fetch_url(url, hop = 0)
      return nil if hop > 3

      uri = URI.parse(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = 8
      http.read_timeout = 15
      response = http.get(uri.request_uri)

      case response
      when Net::HTTPSuccess
        response.body
      when Net::HTTPRedirection
        fetch_url(URI.join(uri.to_s, response['location']).to_s, hop + 1)
      end
    rescue StandardError
      nil
    end

    private

    def inferred_scheme_for(source_url)
      filename = URI.parse(source_url).path.to_s.downcase
      return 'socks5h' if filename.end_with?('socks5.txt') || filename.end_with?('socks5.txt/')
      return 'http' if filename.end_with?('/http.txt') || filename.end_with?('http.txt')
      return 'https' if filename.end_with?('/https.txt') || filename.end_with?('https.txt')

      nil
    rescue URI::InvalidURIError
      nil
    end

    def infer_source_name(source_url)
      uri = URI.parse(source_url)
      uri.path.to_s.split('/').last.to_s.presence || 'list'
    rescue URI::InvalidURIError
      'list'
    end

    def probe_batch(candidates)
      workers = candidates.first(8).map do |entry|
        Thread.new do
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          begin
            success = probe_proxy(entry.proxy_url)
            elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
            { success: success, elapsed: elapsed, duration_ms: (elapsed * 1000).round, error: success ? nil : IOError.new('Proxy probe failed') }
          rescue StandardError => e
            elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
            { success: false, elapsed: elapsed, duration_ms: (elapsed * 1000).round, error: e }
          end
        end
      end

      workers.map(&:value)
    end

    def mark_failed(entry, error)
      now = Time.current
      entry.update_columns(
        status: 'failed',
        failure_count: entry.failure_count.to_i + 1,
        last_failed_at: now,
        last_checked_at: now,
        last_error: safe_error_text(error),
        updated_at: now
      )
    end

    def safe_error_text(error)
      RedmineTgChat::TelegramClient.safe_error_message(error)
    rescue StandardError
      RedmineTgChat::Socks5HTTP.redact_credentials(error.class.name)
    end
  end
end
