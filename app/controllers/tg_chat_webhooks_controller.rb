class TgChatWebhooksController < ActionController::Base
  skip_before_action :verify_authenticity_token, raise: false

  def receive
    secret = RedmineTgChat::Configuration.webhook_secret
    supplied = request.headers['X-Telegram-Bot-Api-Secret-Token'].to_s

    if secret.blank? || !ActiveSupport::SecurityUtils.secure_compare(secret, supplied)
      head :forbidden
      return
    end

    payload = JSON.parse(request.body.read)
    TgChatProcessUpdateJob.perform_later(payload)
    head :ok
  rescue JSON::ParserError
    head :bad_request
  end
end
