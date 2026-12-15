require 'fileutils'

module RedmineTgChat
  class BackgroundPoller
    LOCK_RETRY_SECONDS = 10
    POLLING_DISABLED_SLEEP = 5
    BACKOFF_SECONDS = [2, 5, 15, 30].freeze

    def initialize(client: nil, root: nil, logger: nil)
      @client = client
      @root = root || Rails.root
      @logger = logger || Rails.logger
      @offset = nil
      @backoff_index = 0
      @last_proxy_discovery_at = nil
      @lock_file = nil
      @activated = false
    end

    attr_reader :offset

    def offset_path
      @root.join('tmp', 'redmine_tg_chat_poll_offset')
    end

    def lock_path
      @root.join('tmp', 'redmine_tg_chat_poller.lock')
    end

    def read_offset
      @offset = Integer(File.read(offset_path).strip, exception: false)
      @offset = nil unless @offset
      @offset
    rescue Errno::ENOENT, SystemCallError
      @offset
    end

    def write_offset(value)
      return unless value

      @offset = value.to_i
      FileUtils.mkdir_p(offset_path.dirname)
      temp_path = "#{offset_path}.#{Process.pid}.tmp"
      File.binwrite(temp_path, @offset.to_s)
      File.rename(temp_path, offset_path)
    rescue StandardError => e
      log_error("offset persistence failed: #{e.class}: #{e.message}")
    end

    def acquire_lock!
      FileUtils.mkdir_p(lock_path.dirname)
      @lock_file = File.open(lock_path, File::WRONLY | File::CREAT, 0o600)
      if @lock_file.flock(File::LOCK_EX | File::LOCK_NB)
        true
      else
        @lock_file.close
        @lock_file = nil
        false
      end
    rescue Errno::EACCES, Errno::EAGAIN
      @lock_file&.close
      @lock_file = nil
      false
    rescue IOError, SystemCallError
      @lock_file&.close
      @lock_file = nil
      false
    end

    def release_lock!
      @lock_file&.flock(File::LOCK_UN)
      @lock_file&.close
      @lock_file = nil
    end

    def activate!
      return if @activated

      client.delete_webhook(drop_pending_updates: false)
      Configuration.sync_bot_username!(client)
      client.set_my_commands(bot_commands)
      @activated = true
    rescue TelegramClient::ApiError => e
      log_warn("polling activation failed (#{e.error_code}): #{e.description}")
    rescue StandardError => e
      log_warn("polling activation failed: #{TelegramClient.safe_error_message(e)}")
    end

    def poll_once
      unless Configuration.polling_enabled? && Configuration.bot_token.present?
        sleep(POLLING_DISABLED_SLEEP)
        return 0
      end

      activate! unless @activated
      @offset ||= read_offset
      updates = client.get_updates(offset: @offset, timeout: 10, allowed_updates: ['message'])
      @backoff_index = 0

      Array(updates).each do |update|
        update_id = update['update_id'] || update[:update_id]
        begin
          with_executor_and_connection do
            InboundHandler.process_update(update)
          end
        rescue StandardError => e
          backtrace = e.backtrace&.first
          log_error("update #{update_id} failed: #{e.class}: #{e.message}#{backtrace ? " (#{backtrace})" : ''}")
        ensure
          if update_id
            write_offset(update_id.to_i + 1)
          end
        end
      end

      Array(updates).length
    rescue TelegramClient::ApiError => e
      handle_409(e)
      ensure_proxy_discovery
      sleep(backoff_seconds)
      advance_backoff
      0
    rescue StandardError => e
      ensure_proxy_discovery
      log_error("poll failed: #{e.class}: #{e.message}")
      sleep(backoff_seconds)
      advance_backoff
      0
    end

    def run
      loop do
        unless acquire_lock!
          sleep(LOCK_RETRY_SECONDS)
          next
        end

        begin
          loop do
            unless Configuration.polling_enabled? && Configuration.bot_token.present?
              sleep(POLLING_DISABLED_SLEEP)
              next
            end

            poll_once
          end
        ensure
          release_lock!
        end
      end
    end

    def self.ensure_running!
      RedmineTgChat.ensure_background_poller_started
    end

    def backoff_seconds
      BACKOFF_SECONDS[@backoff_index] || BACKOFF_SECONDS.last
    end

    def bot_commands
      [
        { command: 'start_conversation', description: 'Start conversation mode' },
        { command: 'stop_conversation', description: 'Stop conversation mode' },
        { command: 'status', description: 'View or change issue status' },
        { command: 'watch', description: 'Watch the issue' },
        { command: 'help', description: 'Show available commands' }
      ]
    end

    private

    def client
      @client || TelegramClient.new
    end

    def handle_409(error)
      return unless telegram_conflict?(error)

      begin
        client.delete_webhook(drop_pending_updates: false)
        client.set_my_commands(bot_commands)
      rescue StandardError => cleanup_error
        log_warn("webhook cleanup failed: #{TelegramClient.safe_error_message(cleanup_error)}")
      end
    end

    def telegram_conflict?(error)
      error.respond_to?(:error_code) && (error.error_code.to_i == 409 || error.description.to_s.include?('409') || error.description.to_s.downcase.include?('conflict'))
    end

    def advance_backoff
      @backoff_index = [@backoff_index + 1, BACKOFF_SECONDS.length - 1].min
    end

    def ensure_proxy_discovery
      return unless Configuration.proxy_rotation_enabled?

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if @last_proxy_discovery_at && now - @last_proxy_discovery_at < 60
        return
      end

      should_discover = !TgChatProxyEntry.table_exists?
      if TgChatProxyEntry.table_exists?
        should_discover = TgChatProxyEntry.active_entries.count.zero? &&
                          (TgChatProxyEntry.unchecked_entries.exists? || TgChatProxyEntry.failed_entries.exists?)
      end
      return unless should_discover

      if defined?(TgChatFindProxyJob)
        if TgChatProxyScan.table_exists?
          scan = TgChatProxyScan.where(status: 'running').order(created_at: :desc).first
          unless scan && !scan.stale_running?
            scan&.expire_if_stale!
            scan = TgChatProxyScan.create!(status: 'running',
                                           max_candidates: Configuration.proxy_max_candidates_per_scan,
                                           started_at: Time.current,
                                           processed_log: '[]')
          end
          TgChatFindProxyJob.perform_later(scan.id)
        else
          scan = InMemoryProxyScanStore.create_running!(max_candidates: Configuration.proxy_max_candidates_per_scan)
          TgChatFindProxyJob.perform_later(scan.id)
        end
      else
        ProxyRotator.new.find_working_proxy!(force_rotate: false)
      end
      @last_proxy_discovery_at = now
    rescue StandardError => e
      log_warn("proxy discovery failed: #{TelegramClient.safe_error_message(e)}")
    end

    def with_executor_and_connection
      operation = proc do
        if defined?(ActiveRecord::Base) && ActiveRecord::Base.respond_to?(:connection_pool)
          ActiveRecord::Base.connection_pool.with_connection { yield }
        else
          yield
        end
      end

      if defined?(Rails.application) && Rails.application.respond_to?(:executor)
        Rails.application.executor.wrap(&operation)
      else
        operation.call
      end
    end

    def log_error(message)
      @logger&.error("[redmine_tg_chat] #{message}")
    end

    def log_warn(message)
      @logger&.warn("[redmine_tg_chat] #{message}")
    end
  end
end
