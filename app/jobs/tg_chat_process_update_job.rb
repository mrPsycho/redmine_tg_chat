require 'json'

class TgChatProcessUpdateJob < ActiveJob::Base
  queue_as :default

  def perform(payload)
    update_hash = payload.is_a?(String) ? JSON.parse(payload) : payload
    RedmineTgChat::InboundHandler.process_update(update_hash)
  rescue JSON::ParserError => e
    Rails.logger.warn("[redmine_tg_chat] invalid update payload: #{e.class}: #{e.message}")
  end
end
