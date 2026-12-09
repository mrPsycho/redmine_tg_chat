namespace :redmine_tg_chat do
  desc 'Poll Telegram updates for local/dev deployments'
  task poll: :environment do
    offset = ENV['OFFSET'].presence&.to_i
    client = RedmineTgChat::TelegramClient.new

    puts 'Polling Telegram updates (Ctrl+C to stop)...'
    loop do
      updates = client.get_updates(offset: offset, timeout: 25, allowed_updates: ['message'])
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
