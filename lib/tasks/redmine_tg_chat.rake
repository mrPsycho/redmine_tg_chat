namespace :redmine_tg_chat do
  desc 'Delete expired closed Telegram topics'
  task cleanup_closed_topics: :environment do
    deleted = RedmineTgChat::TopicLifecycle.cleanup_expired_topics!
    puts "Deleted #{deleted} expired closed Telegram topic(s)."
  end

  desc 'Import closed Telegram Desktop forum topics as Redmine issues'
  task import_closed_topics: :environment do
    json_path = ENV['JSON_PATH'].to_s
    abort 'JSON_PATH is required' if json_path.blank?
    project_identifier = ENV['PROJECT'].to_s.strip
    abort 'PROJECT is required' if project_identifier.blank?

    closed_threads = ENV['CLOSED_THREADS'].to_s.split(',').map(&:strip).reject(&:blank?)
    title_overrides = ENV['TITLE_OVERRIDES'].present? ? JSON.parse(ENV['TITLE_OVERRIDES']) : nil
    user_map = ENV['USER_MAP'].present? ? JSON.parse(ENV['USER_MAP']) : nil
    dry_run = %w[1 true yes].include?(ENV['DRY_RUN'].to_s.downcase)
    close_issues = !%w[0 false no].include?(ENV['CLOSE_ISSUES'].to_s.downcase)
    summary = RedmineTgChat::HistoryImporter.import_closed_topics!(
      json_path: json_path,
      project_identifier: project_identifier,
      tracker_name: ENV['TRACKER'].presence,
      closed_status_name: ENV['CLOSED_STATUS'].presence,
      chat_id_override: ENV['CHAT_ID'].presence,
      dry_run: dry_run,
      closed_thread_ids: closed_threads.presence,
      title_overrides: title_overrides,
      user_id_usernames: user_map,
      close_issues: close_issues
    )

    if dry_run
      puts JSON.generate(summary)
    else
      puts "Imported #{summary[:imported_issues].length} closed Telegram topic(s)."
    end
  end

  desc 'Ensure at least three healthy Telegram proxies are active'
  task ensure_working_proxy: :environment do
    next unless RedmineTgChat::Configuration.proxy_rotation_enabled?

    rotator = RedmineTgChat::ProxyRotator.new
    winner = rotator.find_working_proxy!(force_rotate: false)
    abort rotator.last_scan_error || 'No working proxy found' unless winner

    entry = winner.respond_to?(:proxy_url) ? winner : TgChatProxyEntry.find_by(proxy_url: winner.to_s)
    puts "Active proxy pool: #{TgChatProxyEntry.active_entries.count}; selected=#{RedmineTgChat::Socks5HTTP.mask_proxy_url(entry&.proxy_url || winner.to_s)}"
  end

  desc 'Poll Telegram updates for local/dev deployments'
  task poll: :environment do
    offset = ENV['OFFSET'].presence&.to_i
    client = RedmineTgChat::TelegramClient.new

    puts 'Polling Telegram updates (Ctrl+C to stop)...'
    loop do
      updates = client.get_updates(offset: offset, timeout: 10, allowed_updates: ['message'])
      Array(updates).each do |update|
        begin
          RedmineTgChat::InboundHandler.process_update(update)
          update_id = update['update_id'] || update[:update_id]
          offset = update_id.to_i + 1 if update_id
        rescue StandardError => e
          Rails.logger.warn("[redmine_tg_chat] poll update failed: #{e.class}: #{e.message}")
        end
      end
    end
  rescue Interrupt
    puts 'Telegram polling stopped.'
  rescue RedmineTgChat::TelegramClient::ApiError => e
    abort "Telegram polling failed (#{e.error_code}): #{e.description}"
  end
end
