require 'json'

require_relative 'redmine_tg_chat/configuration'
require_relative 'redmine_tg_chat/secret_store'
require_relative 'redmine_tg_chat/socks5_http'
require_relative 'redmine_tg_chat/proxy_rotator'
require_relative 'redmine_tg_chat/sync_context'
require_relative 'redmine_tg_chat/telegram_client'
require_relative 'redmine_tg_chat/chat_verifier'
require_relative 'redmine_tg_chat/formatter'
require_relative 'redmine_tg_chat/topic_lifecycle'
require_relative 'redmine_tg_chat/history_importer'
require_relative 'redmine_tg_chat/outbound_sync'
require_relative 'redmine_tg_chat/inbound_handler'
require_relative 'redmine_tg_chat/in_memory_proxy_scan_store'
require_relative 'redmine_tg_chat/background_poller'

module RedmineTgChat
  @proxy_keeper_mutex = Mutex.new
  @proxy_keeper_pid = nil
  @background_poller_mutex = Mutex.new
  @background_poller_pid = nil

  class << self
    def web_server_process?
      return false if Rails.respond_to?(:env) && Rails.env.test?
      return false if defined?(Rails::Console)
      return false if File.basename($0).downcase == 'rake'
      return false if $PROGRAM_NAME.to_s =~ /\brake\b/

      program = File.basename($PROGRAM_NAME).downcase
      return false if %w[rake rails rspec ruby].include?(program)
      return false if ARGV.include?('runner') || ARGV.include?('console')

      defined?(Puma::Const) || defined?(PhusionPassenger) || defined?(Rails::Server)
    end

    def ensure_background_poller_started
      return unless web_server_process?

      pid = Process.pid
      @background_poller_mutex.synchronize do
        return if @background_poller_pid == pid
        @background_poller_pid = pid
      end

      Thread.new do
        sleep 5
        BackgroundPoller.new.run
      end
    end

    def ensure_proxy_keeper_started
      return unless web_server_process?

      pid = Process.pid
      @proxy_keeper_mutex.synchronize do
        return if @proxy_keeper_pid == pid
        @proxy_keeper_pid = pid
      end

      Thread.new do
        sleep 60
        loop do
          begin
            Rails.application.executor.wrap do
              if Configuration.proxy_rotation_enabled? &&
                 TgChatProxyEntry.table_exists?
                rotator = ProxyRotator.new
                TgChatProxyEntry.active_entries.find_each do |entry|
                  healthy = begin
                    rotator.send(:probe_proxy, entry.proxy_url)
                  rescue StandardError
                    false
                  end
                  unless healthy
                    entry.update_columns(status: 'failed', failure_count: entry.failure_count.to_i + 1,
                                         last_failed_at: Time.current, last_checked_at: Time.current,
                                         updated_at: Time.current)
                  end
                end
                if TgChatProxyEntry.active_entries.count < 3
                  if TgChatProxyEntry.maximum(:updated_at).blank? ||
                     TgChatProxyEntry.maximum(:updated_at) < 10.minutes.ago
                    rotator.refresh_lists!
                  end
                  rotator.find_working_proxy!(force_rotate: false)
                end
              end
              OutboundSync.retry_unsynced!(since: 7.days.ago, limit: 50)
              TopicLifecycle.cleanup_expired_topics!
            end
          rescue StandardError => e
            Rails.logger.warn(
              "[redmine_tg_chat] proxy keeper check failed: " \
              "#{TelegramClient.safe_error_message(e)}"
            )
          ensure
            sleep 300
          end
        end
      end
    end
  end

  def self.apply_patches!
    require_relative 'redmine_tg_chat/patches/issue_patch'
    require_relative 'redmine_tg_chat/patches/journal_patch'
    require_relative 'redmine_tg_chat/patches/journal_detail_patch'
    require_relative 'redmine_tg_chat/patches/attachment_patch'
    require_relative 'redmine_tg_chat/patches/user_preference_patch'
    require_relative 'redmine_tg_chat/patches/projects_helper_patch'
    require_relative 'redmine_tg_chat/patches/setting_patch'
    require_relative 'redmine_tg_chat/hooks/view_hooks'

    Issue.include(Patches::IssuePatch) unless Issue.included_modules.include?(Patches::IssuePatch)
    Journal.include(Patches::JournalPatch) unless Journal.included_modules.include?(Patches::JournalPatch)
    JournalDetail.include(Patches::JournalDetailPatch) if defined?(JournalDetail) && !JournalDetail.included_modules.include?(Patches::JournalDetailPatch)
    Attachment.include(Patches::AttachmentPatch) if defined?(Attachment) && !Attachment.included_modules.include?(Patches::AttachmentPatch)
    UserPreference.include(Patches::UserPreferencePatch) unless UserPreference.included_modules.include?(Patches::UserPreferencePatch)
    ProjectsHelper.prepend(Patches::ProjectsHelperPatch) unless ProjectsHelper.ancestors.include?(Patches::ProjectsHelperPatch)
    Setting.include(Patches::SettingPatch) unless Setting.included_modules.include?(Patches::SettingPatch)

    Hooks::ViewHooks
  end
end
