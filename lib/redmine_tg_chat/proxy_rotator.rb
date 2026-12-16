require 'json'
require 'net/http'
require 'openssl'
require 'thread'
require 'uri'

module RedmineTgChat
  class ProxyRotator
    Candidate = Struct.new(:proxy_url)
    MAX_PROXY_ATTEMPTS = 20

    @mutex = Mutex.new
    @last_used_proxy_url = nil
    @working_pool = []
    @cursor = 0

    class << self
      attr_reader :working_pool

      def record_working_proxy(proxy_url)
        @mutex.synchronize do
          @working_pool = (@working_pool + [proxy_url]).uniq
        end
      end

      def next_tableless_proxy(exclude: [])
        @mutex.synchronize do
          candidates = @working_pool.reject { |url| Array(exclude).include?(url) }
          return nil if candidates.empty?

          if @last_used_proxy_url
            last_index = @working_pool.index(@last_used_proxy_url)
            if last_index
              candidates.each_with_index do |url, _|
                pool_index = (@working_pool.index(url) || 0)
                next unless pool_index > last_index
                @last_used_proxy_url = url
                return url
              end
            end
          end

          @last_used_proxy_url = candidates.first
        end
      end

      def mark_tableless_failed(proxy_url)
        @mutex.synchronize { @working_pool.delete(proxy_url) }
      end

      def last_used_proxy_url
        @mutex.synchronize { @last_used_proxy_url }
      end
    end

    def initialize(api_base_url: nil, bot_token: nil, proxy_list_urls: nil,
                   proxy_probe_timeout: nil, proxy_max_candidates: nil)
      @api_base_url = (api_base_url || RedmineTgChat::Configuration.api_base_url).to_s.sub(%r{/+\z}, '')
      @bot_token = (bot_token.nil? ? RedmineTgChat::Configuration.bot_token : bot_token).to_s
      @proxy_list_urls = proxy_list_urls
      @proxy_probe_timeout = proxy_probe_timeout
      @proxy_max_candidates = proxy_max_candidates
      @proxy_list_fetch_errors = []
      @last_scan_error = nil
      @last_refresh_candidates = []
    end

    attr_reader :last_scan_error

    def refresh_lists!
      @proxy_list_fetch_errors = []
      fetched_sources = 0
      discovered = {}

      source_candidates = []
      configured_urls.each do |source_url|
        body = fetch_url(source_url)
        if body.nil?
          @proxy_list_fetch_errors << "#{source_url}: no successful HTTP response"
          next
        end

        fetched_sources += 1
        source_candidates << [source_url, parse_proxy_list(body, source_url)]
      rescue StandardError => e
        @proxy_list_fetch_errors << safe_error_text(e)
        next
      end

      round_robin_interleave(source_candidates).each do |proxy_url, source_url|
        discovered[proxy_url] ||= source_url
      end
      @last_refresh_candidates = discovered.keys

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
          elsif entry.status == 'failed' &&
                (entry.last_checked_at.blank? || entry.last_checked_at < 20.minutes.ago)
            entry.update_columns(status: 'unchecked', failure_count: 0,
                                 last_checked_at: nil, last_error: nil, updated_at: Time.current)
          end
        end

        fetched_urls = discovered.keys
        TgChatProxyEntry.where.not(proxy_url: fetched_urls).where.not(status: 'active').delete_all if fetched_urls.any?
      end

      {
        fetched_sources: fetched_sources,
        added: added,
        total: TgChatProxyEntry.table_exists? ? TgChatProxyEntry.count : 0,
        candidate_count: discovered.length,
        errors: @proxy_list_fetch_errors.dup
      }
    end

    def configured_urls
      if @proxy_list_urls.present?
        Array(@proxy_list_urls).flat_map { |value| value.to_s.lines }
                               .map(&:strip)
                               .reject(&:blank?)
                               .uniq
      else
        RedmineTgChat::Configuration.proxy_list_urls
      end
    end

    def proxy_probe_timeout
      value = @proxy_probe_timeout.present? ? @proxy_probe_timeout.to_i : RedmineTgChat::Configuration.proxy_probe_timeout
      [[value, 2].max, 30].min
    end

    def proxy_max_candidates
      value = @proxy_max_candidates.present? ? @proxy_max_candidates.to_i : RedmineTgChat::Configuration.proxy_max_candidates_per_scan
      [[value, 5].max, 200].min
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
        return true if error.retryable?
        return true if error.description.to_s.include?('Invalid JSON')

        return false
      end

      false
    end

    def execute_with_rotation
      raise ArgumentError, 'A proxy rotation block is required' unless block_given?
      attempted = []
      ensure_working_proxy_pool_before_request!

      loop do
        break_attempts = attempted.length >= MAX_PROXY_ATTEMPTS
        raise TelegramClient::ApiError.new(0, "Proxy transport failed after #{MAX_PROXY_ATTEMPTS} attempts") if break_attempts

        proxy_url = checkout_next_working_proxy!(exclude: attempted)
        unless proxy_url
          ensure_working_proxy_pool_before_request!(force_refresh: true)
          proxy_url = checkout_next_working_proxy!(exclude: attempted)
        end
        raise TelegramClient::ApiError.new(0, 'No working proxy found in rotation pool') unless proxy_url

        attempted << proxy_url
        begin
          result = yield proxy_url
          mark_proxy_succeeded(proxy_url)
          return result
        rescue StandardError => e
          unless proxy_transport_error?(e)
            raise
          end
          mark_proxy_failed(proxy_url, e)
          if e.is_a?(RedmineTgChat::TelegramClient::ApiError) &&
             e.error_code.to_i == 429 && e.retry_after
            sleep([e.retry_after, 60].min)
          end
          if TgChatProxyEntry.table_exists? &&
             (TgChatProxyEntry.active_entries.count.zero? ||
              TgChatProxyEntry.maximum(:updated_at).nil? ||
              TgChatProxyEntry.maximum(:updated_at) < 15.minutes.ago)
            ensure_working_proxy_pool_before_request!(force_refresh: true)
          end
          next
        end
      end
    end

    def ensure_working_proxy_pool_before_request!(force_refresh: false)
      return unless TgChatProxyEntry.table_exists?
      active_count = TgChatProxyEntry.active_entries.count
      newest_check = TgChatProxyEntry.active_entries.maximum(:updated_at)
      stale = newest_check.blank? || newest_check < 15.minutes.ago

      if force_refresh || active_count.zero? || stale || active_count < 2
        find_working_proxy!(force_rotate: false)
      end
      enqueue_replenishment_scan_if_needed
    rescue StandardError => e
      @last_scan_error = safe_error_text(e)
    end

    def enqueue_replenishment_scan_if_needed
      return unless defined?(TgChatFindProxyJob) && defined?(TgChatProxyScan)
      return unless TgChatProxyEntry.table_exists? && TgChatProxyScan.table_exists?

      active_count = TgChatProxyEntry.active_entries.count
      newest_check = TgChatProxyEntry.active_entries.maximum(:updated_at)
      return if active_count >= 3 && newest_check.present? && newest_check >= 15.minutes.ago

      running = TgChatProxyScan.where(status: 'running').order(created_at: :desc, id: :desc).first
      return if running && (!running.stale_running?)

      scan = running&.stale_running? ? (running.expire_if_stale!; TgChatProxyScan.create!(status: 'running', max_candidates: proxy_max_candidates, started_at: Time.current, processed_log: '[]')) :
                                       TgChatProxyScan.create!(status: 'running', max_candidates: proxy_max_candidates, started_at: Time.current, processed_log: '[]')
      TgChatFindProxyJob.perform_later(scan.id)
    rescue StandardError
      nil
    end

    def checkout_next_working_proxy!(exclude: [])
      if TgChatProxyEntry.table_exists?
        attempted = Array(exclude).map(&:to_s)
        candidates = TgChatProxyEntry.active_entries
                                     .order(updated_at: :asc, position: :asc, id: :asc)
                                     .to_a
                                     .reject { |entry| attempted.include?(entry.proxy_url) }

        unless candidates.empty?
          last_used = self.class.last_used_proxy_url
          if candidates.length > 1 && last_used.present?
            not_last_used = candidates.reject { |entry| entry.proxy_url == last_used }
            candidates = not_last_used unless not_last_used.empty?
          end
        end

        candidate = candidates.first
        unless candidate
          remaining = TgChatProxyEntry.unchecked_entries.exists? ||
                      TgChatProxyEntry.failed_entries.exists?
          if remaining
            winner = find_working_proxy!(force_rotate: false)
            candidate = winner.respond_to?(:proxy_url) ? winner : TgChatProxyEntry.find_by(proxy_url: winner)
            candidate = nil if candidate && attempted.include?(candidate.proxy_url)
          end
          unless candidate
            fallback = TgChatProxyEntry.active_entries
                                       .order(updated_at: :asc, position: :asc, id: :asc)
                                       .to_a
                                       .reject { |entry| attempted.include?(entry.proxy_url) }
            candidate = fallback.first
          end
        end
        if candidate
          proxy_url = candidate.respond_to?(:proxy_url) ? candidate.proxy_url : candidate.to_s
          record_last_used(proxy_url)
          candidate.update_columns(last_checked_at: Time.current, updated_at: Time.current) if candidate.respond_to?(:update_columns)
          return proxy_url
        end
        nil
      else
        proxy_url = self.class.next_tableless_proxy(exclude: exclude)
        return proxy_url if proxy_url

        winner = find_working_proxy_without_tables!(nil)
        proxy_url = winner.respond_to?(:proxy_url) ? winner.proxy_url : winner.to_s
        proxy_url.present? ? proxy_url : nil
      end
    end

    def record_last_used(proxy_url)
      self.class.instance_variable_get(:@mutex).synchronize do
        self.class.instance_variable_set(:@last_used_proxy_url, proxy_url)
      end
    end

    def mark_proxy_succeeded(proxy_url)
      if TgChatProxyEntry.table_exists?
        entry = TgChatProxyEntry.find_by(proxy_url: proxy_url)
        entry&.update_columns(status: 'active', last_checked_at: Time.current,
                              last_succeeded_at: Time.current, last_error: nil,
                              failure_count: 0, updated_at: Time.current)
      else
        self.class.record_working_proxy(proxy_url)
      end
    end

    def mark_proxy_failed(proxy_url, error)
      if TgChatProxyEntry.table_exists?
        entry = TgChatProxyEntry.find_by(proxy_url: proxy_url)
        mark_failed(entry, error) if entry
      else
        self.class.mark_tableless_failed(proxy_url)
      end
    end

    def find_working_proxy!(force_rotate: false, on_batch: nil)
      @last_scan_error = nil

      unless TgChatProxyEntry.table_exists?
        return find_working_proxy_without_tables!(on_batch)
      end

      refresh_result = refresh_lists! if TgChatProxyEntry.count.zero?
      if TgChatProxyEntry.count.zero?
        @last_scan_error = if refresh_result && refresh_result[:candidate_count].to_i.zero?
                             refresh_result[:fetched_sources].to_i.zero? ?
                               'Failed to fetch proxy lists: no sources could be fetched' :
                               'Proxy lists fetched, but contained no usable proxies'
                           else
                             'No cached or fetched proxies are available'
                           end
        return nil
      end

      if force_rotate
        TgChatProxyEntry.active_entries.update_all(status: 'unchecked', updated_at: Time.current)
      end

      stale = 15.minutes.ago
      stale_active_found = false
      TgChatProxyEntry.active_entries.find_each do |entry|
        if entry.updated_at.blank? || entry.updated_at < stale
          stale_active_found = true
          entry.update_columns(status: 'unchecked', updated_at: Time.current)
        end
      end
      if TgChatProxyEntry.maximum(:updated_at).present? && TgChatProxyEntry.maximum(:updated_at) < stale
        refresh_result = refresh_lists!
      elsif stale_active_found
        refresh_result = refresh_lists!
      end

      scanned = 0
      first_winner = nil
      while scanned < proxy_max_candidates
        candidates = TgChatProxyEntry.unchecked_entries.ordered_candidates.limit(32).to_a
        if candidates.empty?
          candidates = TgChatProxyEntry.failed_entries
                                       .order(last_checked_at: :asc, position: :asc, id: :asc)
                                       .limit(32).to_a
          candidates.each { |entry| entry.update_columns(status: 'unchecked', updated_at: Time.current) }
        end
        break if candidates.empty?

        batch_limit = [32, proxy_max_candidates - scanned].min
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
          first_winner ||= winner
          candidates.zip(results).each do |entry, result|
            next unless result[:success]
            entry.update_columns(status: 'active', last_checked_at: Time.current,
                                 last_succeeded_at: Time.current, failure_count: 0,
                                 last_error: nil, updated_at: Time.current)
            record_last_used(entry.proxy_url)
          end
          if TgChatProxyEntry.active_entries.count >= 3
            return winner
          end
        end
      end

      return first_winner if first_winner

      source_note = @proxy_list_fetch_errors.any? ?
        "(#{@proxy_list_fetch_errors.length} list source#{@proxy_list_fetch_errors.length == 1 ? '' : 's'} failed)" :
        nil
      @last_scan_error = "No working proxy found after checking #{scanned} candidates"
      @last_scan_error += " #{source_note}" if source_note
      @last_scan_error += ': ' + @proxy_list_fetch_errors.join('; ') if @proxy_list_fetch_errors.any?
      nil
    end

    def find_working_proxy_without_tables!(on_batch)
      refresh_result = refresh_lists!
      candidates = @last_refresh_candidates.first(proxy_max_candidates)

      if candidates.empty?
        @last_scan_error = if refresh_result[:fetched_sources].to_i.zero?
                             "Failed to fetch proxy lists: #{@proxy_list_fetch_errors.join('; ')}"
                           else
                             'Proxy lists fetched, but contained no usable proxies'
                           end
        return nil
      end

      entries = candidates.map { |url| Candidate.new(url) }
      scanned = 0
      working = []

      while scanned < candidates.length
        batch = entries.slice(scanned, 32) || []
        break if batch.empty?
        results = probe_batch(batch)
        scanned += batch.length

        batch_results = batch.zip(results).map do |entry, result|
          {
            'proxy_url' => RedmineTgChat::Socks5HTTP.mask_proxy_url(entry.proxy_url),
            'status' => result[:success] ? 'ok' : 'failed',
            'error' => result[:success] ? nil : safe_error_text(result[:error]),
            'duration_ms' => result[:duration_ms]
          }
        end
        on_batch.call(batch_results) if on_batch

        winner = batch.zip(results).find { |_entry, result| result[:success] }
        if winner
          batch.zip(results).each do |entry, result|
            next unless result[:success]
            self.class.record_working_proxy(entry.proxy_url)
            working << entry.proxy_url unless working.include?(entry.proxy_url)
            persist_fallback_proxy!(entry.proxy_url) if working.length == 1
          end
          break if working.length >= 3
        end
      end

      if working.any?
        proxy_url = self.class.next_tableless_proxy
        proxy_url || working.first
        record_last_used(proxy_url || working.first)
        persist_fallback_proxy!(proxy_url || working.first)
        return proxy_url || working.first
      end

      source_note = @proxy_list_fetch_errors.any? ?
        "(#{@proxy_list_fetch_errors.length} list source#{@proxy_list_fetch_errors.length == 1 ? '' : 's'} failed)" :
        nil
      @last_scan_error = "No working proxy found after checking #{scanned} candidates"
      @last_scan_error += " #{source_note}" if source_note
      @last_scan_error += ': ' + @proxy_list_fetch_errors.join('; ') if @proxy_list_fetch_errors.any?
      nil
    end

    def probe_proxy(proxy_url)
      uri = URI.parse("#{@api_base_url}/")
      base_path = uri.path.to_s.sub(%r{/+\z}, '')
      token = @bot_token.present? ? @bot_token : '000000:probe'
      uri.path = "#{base_path}/bot#{token}/getMe"

      http = RedmineTgChat::Socks5HTTP.build_http(
        uri,
        proxy_url: proxy_url,
        open_timeout: proxy_probe_timeout,
        read_timeout: proxy_probe_timeout
      )
      begin
        response = http.get(uri.request_uri)
        payload = JSON.parse(response.body)
        return true if payload.is_a?(Hash) &&
                       payload['ok'] == true &&
                       response.is_a?(Net::HTTPSuccess)
        return true if payload.is_a?(Hash) &&
                       payload['ok'] == false &&
                       [401, 404].include?(payload['error_code'].to_i) &&
                       payload['description'].is_a?(String) &&
                       !payload['description'].strip.empty?
        false
      rescue JSON::ParserError
        false
      ensure
        http.finish rescue nil if http.started?
      end
    end

    def fetch_url(url, hop = 0)
      return nil if hop > 3

      uri = URI.parse(url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = 8
      http.read_timeout = 15
      http.write_timeout = 15 if http.respond_to?(:write_timeout=)
      http.ssl_timeout = 8 if http.respond_to?(:ssl_timeout=)
      http.continue_timeout = 1 if http.respond_to?(:continue_timeout=)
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

    def round_robin_interleave(source_candidates)
      result = []
      indexes = Hash.new(0)
      loop do
        added = false
        source_candidates.each do |source_url, urls|
          index = indexes[source_url]
          if index < urls.length
            result << [urls[index], source_url]
            indexes[source_url] = index + 1
            added = true
          end
        end
        break unless added
      end
      result
    end

    def persist_fallback_proxy!(proxy_url)
      return unless defined?(Setting)
      current = Setting.plugin_redmine_tg_chat rescue {}
      hash = if current.respond_to?(:to_unsafe_h)
               current.to_unsafe_h
             elsif current.respond_to?(:to_h)
               current.to_h
             else
               {}
             end
      hash = hash.each_with_object({}) { |(key, value), memo| memo[key.to_s] = value }
      hash['proxy_url'] = proxy_url
      Setting.plugin_redmine_tg_chat = hash
    rescue StandardError
      nil
    end

    def inferred_scheme_for(source_url)
      filename = URI.parse(source_url).path.to_s.downcase
      return 'socks5h' if filename.include?('/socks5_list/') && filename.end_with?('/proxy.txt')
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
      workers = candidates.first(32).map do |entry|
        thread = Thread.new do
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
        [thread, entry]
      end

      batch_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) +
                       proxy_probe_timeout.to_f + 2.0
      workers.map do |thread, entry|
        remaining = batch_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        unless thread.join([remaining, 0.01].max)
          remaining = batch_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if remaining > 0
            thread.join([remaining, 0.01].max)
          end
        end
        if thread.alive?
          thread.kill
          thread.join(0.2)
          elapsed = proxy_probe_timeout.to_f + 2.0
          elapsed_error = Net::OpenTimeout.new("Proxy probe watchdog timed out after #{elapsed.round(1)} seconds")
          { success: false, elapsed: elapsed, duration_ms: (elapsed * 1000).round, error: elapsed_error }
        else
          thread.value
        end
      end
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
