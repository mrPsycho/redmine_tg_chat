namespace :redmine_tg_chat do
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
