require 'securerandom'
require 'thread'

module RedmineTgChat
  module InMemoryProxyScanStore
    @mutex = Mutex.new
    @scans = {}

    module_function

    def create_running!(max_candidates:)
      now = Time.respond_to?(:current) ? Time.current : Time.now
      id = "mem-#{SecureRandom.uuid}"
      scan = {
        'id' => id,
        'status' => 'running',
        'scanned_count' => 0,
        'max_candidates' => max_candidates.to_i,
        'found_proxy' => nil,
        'error_message' => nil,
        'processed' => [],
        'started_at' => now,
        'finished_at' => nil,
        'updated_at' => now
      }
      @mutex.synchronize { @scans[id] = scan }
      Scan.new(id)
    end

    def find(id)
      scan = @mutex.synchronize { @scans[id.to_s]&.dup }
      found = scan ? Scan.new(scan['id']) : nil
      found&.expire_if_stale!
      found
    end

    def latest
      id = @mutex.synchronize do
        @scans.keys.sort_by { |key| @scans[key]['started_at'].to_f }.last
      end
      id ? find(id) : nil
    end

    class Scan
      STALE_TIMEOUT = 300

      def initialize(id)
        @id = id
      end

      def id
        @id
      end

      def status
        snapshot['status']
      end

      def total_candidates
        snapshot['max_candidates'].to_i
      end

      def checked_candidates
        snapshot['scanned_count'].to_i
      end

      def working_proxy_url
        snapshot['found_proxy']
      end

      def processed_proxies
        snapshot['processed'].is_a?(Array) ? snapshot['processed'] : []
      end

      def error_message
        snapshot['error_message']
      end

      def started_at
        snapshot['started_at']
      end

      def finished_at
        snapshot['finished_at']
      end

      def updated_at
        snapshot['updated_at']
      end

      def expire_if_stale!
        current = snapshot
        updated = current['updated_at'] || current['started_at']
        if current['status'] == 'running' &&
           updated &&
           updated.to_f < (Time.respond_to?(:current) ? Time.current : Time.now).to_f - STALE_TIMEOUT
          mark_timed_out!
        end
        self
      end

      def stale_running?
        current = snapshot
        current['status'] == 'running' &&
          (current['updated_at'] || current['started_at']).to_f < (Time.respond_to?(:current) ? Time.current : Time.now).to_f - STALE_TIMEOUT
      end

      def append_processed!(batch_results)
        entries = Array(batch_results)
        @mutex = InMemoryProxyScanStore.instance_variable_get(:@mutex)
        @scans = InMemoryProxyScanStore.instance_variable_get(:@scans)
        @mutex.synchronize do
          scan = @scans[@id]
          next if scan.nil?
          scan['processed'] += entries
          scan['scanned_count'] = scan['scanned_count'].to_i + entries.length
          scan['updated_at'] = Time.respond_to?(:current) ? Time.current : Time.now
        end
      end

      def mark_succeeded!(proxy_url)
        update_status!('completed', found_proxy: proxy_url)
      end

      def mark_found!(proxy_url)
        mutex = InMemoryProxyScanStore.instance_variable_get(:@mutex)
        scans = InMemoryProxyScanStore.instance_variable_get(:@scans)
        mutex.synchronize do
          scan = scans[@id]
          next if scan.nil?
          scan['found_proxy'] = proxy_url
          scan['updated_at'] = Time.respond_to?(:current) ? Time.current : Time.now
        end
      end

      def mark_failed!(message)
        update_status!('failed', error_message: message)
      end

      def mark_timed_out!
        update_status!('failed', error_message: 'Proxy scan timed out')
      end

      def as_status_json
        current = snapshot
        {
          id: current['id'],
          status: current['status'],
          scanned_count: current['scanned_count'],
          max_candidates: current['max_candidates'],
          found_proxy: current['found_proxy'],
          error_message: current['error_message'],
          processed: current['processed'],
          started_at: iso8601(current['started_at']),
          finished_at: iso8601(current['finished_at'])
        }
      end

      private

      def snapshot
        mutex = InMemoryProxyScanStore.instance_variable_get(:@mutex)
        scans = InMemoryProxyScanStore.instance_variable_get(:@scans)
        mutex.synchronize { (scans[@id] || {}).dup }
      end

      def update_status!(status, found_proxy: nil, error_message: nil)
        now = Time.respond_to?(:current) ? Time.current : Time.now
        mutex = InMemoryProxyScanStore.instance_variable_get(:@mutex)
        scans = InMemoryProxyScanStore.instance_variable_get(:@scans)
        mutex.synchronize do
          scan = scans[@id]
          next if scan.nil?
          scan['status'] = status
          scan['found_proxy'] = found_proxy if found_proxy
          scan['error_message'] = error_message if error_message
          scan['finished_at'] = now
          scan['updated_at'] = now
        end
      end

      def iso8601(value)
        value.respond_to?(:iso8601) ? value.iso8601 : nil
      end
    end
  end
end
