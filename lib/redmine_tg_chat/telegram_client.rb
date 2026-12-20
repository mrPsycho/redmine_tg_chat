require 'json'
require 'net/http'
require 'securerandom'
require 'uri'

module RedmineTgChat
  class TelegramClient
    PROXY_URL_NOT_PROVIDED = Object.new.freeze

    class ApiError < StandardError
      attr_reader :error_code, :description, :retry_after

      def retryable?
        return true if @retryable

        @error_code.to_i == 429 ||
          @error_code.to_i >= 500 ||
          @error_code.to_i == 0
      end

      def initialize(error_code, description, retry_after: nil, retryable: nil)
        @retryable = retryable
        @retry_after = retry_after.to_i.positive? ? retry_after.to_i : nil
        @error_code = error_code
        @description = RedmineTgChat::Socks5HTTP.redact_credentials(description.to_s)
        begin
          token = RedmineTgChat::Configuration.bot_token.to_s
          @description = @description.gsub(token, '[REDACTED]') if token.present?
        rescue StandardError
        end
        super("Telegram API #{error_code}: #{@description}")
      end
    end

    def initialize(token = nil, api_base_url: nil, proxy_url: PROXY_URL_NOT_PROVIDED)
      @bot_token = (token.nil? ? RedmineTgChat::Configuration.bot_token : token).to_s
      configured_base_url = api_base_url.nil? ? RedmineTgChat::Configuration.api_base_url : api_base_url
      @api_base_url = configured_base_url.to_s.strip.sub(%r{/+\z}, '').presence || 'https://api.telegram.org'
      @proxy_url_explicit = proxy_url.equal?(PROXY_URL_NOT_PROVIDED) == false
      @proxy_url = @proxy_url_explicit ? proxy_url : RedmineTgChat::Configuration.proxy_url
      @use_proxy_rotation = !@proxy_url_explicit && RedmineTgChat::Configuration.proxy_rotation_enabled?
    end

    def self.safe_error_message(error)
      token = RedmineTgChat::Configuration.bot_token.to_s
      message = error.message.to_s
      message = message.gsub(token, '[REDACTED]') if token.present?
      message = RedmineTgChat::Socks5HTTP.redact_credentials(message)
      message
    end

    def get_me
      api_request('getMe')
    end

    def get_chat(chat_id:)
      api_request('getChat', chat_id: chat_id)
    end

    def get_chat_member(chat_id:, user_id:)
      api_request('getChatMember', chat_id: chat_id, user_id: user_id)
    end

    def create_forum_topic(chat_id:, name:)
      api_request('createForumTopic', { chat_id: chat_id, name: name.to_s.slice(0, 128) }, read_timeout: 20)
    end

    def edit_forum_topic(chat_id:, message_thread_id:, name:)
      api_request('editForumTopic', chat_id: chat_id,
                 message_thread_id: message_thread_id,
                 name: name.to_s.slice(0, 128),
                 read_timeout: 20)
    end

    def close_forum_topic(chat_id:, message_thread_id:)
      api_request('closeForumTopic', { chat_id: chat_id, message_thread_id: message_thread_id }, read_timeout: 20)
    end

    def reopen_forum_topic(chat_id:, message_thread_id:)
      api_request('reopenForumTopic', { chat_id: chat_id, message_thread_id: message_thread_id }, read_timeout: 20)
    end

    def delete_forum_topic(chat_id:, message_thread_id:)
      api_request('deleteForumTopic', { chat_id: chat_id, message_thread_id: message_thread_id }, read_timeout: 20)
    end

    def send_message(chat_id:, text:, message_thread_id: nil, parse_mode: 'HTML', disable_web_page_preview: true)
      params = { chat_id: chat_id, text: text.to_s, parse_mode: parse_mode,
                 disable_web_page_preview: disable_web_page_preview }
      params[:message_thread_id] = message_thread_id if message_thread_id
      api_request('sendMessage', params, read_timeout: 20)
    end

    def send_photo(chat_id:, file_path:, filename:, content_type:, caption: nil, message_thread_id: nil)
      multipart_request('sendPhoto', 'photo', file_path, filename, content_type,
                        chat_id: chat_id, caption: caption, message_thread_id: message_thread_id)
    end

    def send_document(chat_id:, file_path:, filename:, content_type:, caption: nil, message_thread_id: nil)
      multipart_request('sendDocument', 'document', file_path, filename, content_type,
                        chat_id: chat_id, caption: caption, message_thread_id: message_thread_id)
    end

    def get_file(file_id)
      api_request('getFile', file_id: file_id)
    end

    def download_file(file_path)
      raise ArgumentError, 'Telegram file path is missing' if file_path.blank?

      uri = URI("#{@api_base_url}/file/bot#{@bot_token}/#{file_path.sub(%r{\A/+}, '')}")
      execute_http(uri) do |active_uri|
        http = build_http(active_uri)
        response = http.get(active_uri.request_uri)
        raise ApiError.new(response.code.to_i, 'file download failed') unless response.is_a?(Net::HTTPSuccess)

        response.body
      end
    rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET,
           Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ETIMEDOUT, Errno::EPIPE,
           IOError, EOFError, SocketError, OpenSSL::SSL::SSLError,
           Net::HTTPClientException, Net::HTTPFatalError, Net::HTTPBadResponse,
           RedmineTgChat::Socks5HTTP::ProxyError => e
      raise ApiError.new(0, "HTTP file download failed: #{e.class.name}")
    end

    def set_webhook(url:, secret_token:, allowed_updates: ['message'])
      api_request('setWebhook', url: url, secret_token: secret_token, allowed_updates: Array(allowed_updates))
    end

    def delete_webhook(drop_pending_updates: false)
      api_request('deleteWebhook', drop_pending_updates: drop_pending_updates)
    end

    def get_webhook_info
      call('getWebhookInfo', {})
    end

    def get_updates(offset: nil, timeout: 10, allowed_updates: ['message'])
      params = { timeout: timeout, allowed_updates: Array(allowed_updates) }
      params[:offset] = offset if offset
      api_request('getUpdates', params, read_timeout: [timeout.to_i + 15, 25].max)
    end

    def set_my_commands(commands)
      api_request('setMyCommands', commands: Array(commands))
    end

    private

    def call(method_name, params = nil, read_timeout: nil, **kwargs)
      api_request(method_name, params, read_timeout: read_timeout, **kwargs)
    end

    def api_request(method_name, params = nil, read_timeout: nil, **kwargs)
      params = (params || {}).merge(kwargs)
      raise ApiError.new(401, 'Bot token is not configured') if @bot_token.blank?

      uri = URI("#{@api_base_url}/bot#{@bot_token}/#{method_name}")
      request = Net::HTTP::Post.new(uri)
      request['Content-Type'] = 'application/json'
      request.body = JSON.generate(params)
      response = perform_http(uri, request, read_timeout: read_timeout)
      parse_response(response)
    end

    def multipart_request(method_name, field_name, file_path, filename, content_type, fields)
      raise ApiError.new(401, 'Bot token is not configured') if @bot_token.blank?
      raise ArgumentError, 'Attachment file is missing' unless File.file?(file_path)

      file_size = File.size(file_path)
      raise ArgumentError, 'Attachment file is empty' if file_size.zero?

      uri = URI("#{@api_base_url}/bot#{@bot_token}/#{method_name}")
      boundary = "----RedmineTgChat#{SecureRandom.hex(16)}"
      request = Net::HTTP::Post.new(uri)
      request['Content-Type'] = "multipart/form-data; boundary=#{boundary}"
      body = ''.b

      fields.each do |key, value|
        next if value.nil? || value == ''
        body << "--#{boundary}\r\n"
        body << "Content-Disposition: form-data; name=\"#{key}\"\r\n\r\n"
        body << "#{value}\r\n"
      end

      body << "--#{boundary}\r\n"
      body << "Content-Disposition: form-data; name=\"#{field_name}\"; filename=\"#{escape_filename(filename)}\"\r\n"
      body << "Content-Type: #{content_type.presence || 'application/octet-stream'}\r\n\r\n"
      body << File.binread(file_path).b
      body << "\r\n--#{boundary}--\r\n"
      # Cache the complete multipart body and reset it for every proxy attempt.
      # Net::HTTP must receive the same bytes if ProxyRotator switches proxies.
      request.body = body.b.dup
      parse_response(perform_http(uri, request, read_timeout: 45))
    end

    def perform_http(uri, request, read_timeout: nil)
      execute_http(uri) do |active_uri|
        http = build_http(active_uri, read_timeout: read_timeout)
        request.body = request.body.b.dup if request.respond_to?(:body) && request.body
        http.request(request)
      end
    rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET,
           Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::ETIMEDOUT, Errno::EPIPE,
           IOError, EOFError, SocketError, OpenSSL::SSL::SSLError,
           Net::HTTPClientException, Net::HTTPFatalError, Net::HTTPBadResponse,
           RedmineTgChat::Socks5HTTP::ProxyError => e
      raise ApiError.new(0, "HTTP request failed: #{e.class.name}")
    end

    def execute_http(uri)
      if @use_proxy_rotation
        RedmineTgChat::ProxyRotator.new(api_base_url: @api_base_url, bot_token: @bot_token)
                                   .execute_with_rotation do |active_proxy|
          old_proxy_url = @proxy_url
          @proxy_url = active_proxy
          yield uri
        ensure
          @proxy_url = old_proxy_url
        end
      else
        yield uri
      end
    end

    def parse_response(response)
      payload = JSON.parse(response.body)
      unless payload.is_a?(Hash)
        raise ApiError.new(0, 'Invalid JSON/HTML proxy response', retryable: true)
      end
      unless payload.key?('ok') &&
             (payload['ok'] == true ||
              (payload['ok'] == false && payload['description'].is_a?(String)))
        raise ApiError.new(0, 'Invalid JSON/HTML proxy response', retryable: true)
      end
      unless payload['ok']
        error_code = payload['error_code'] || response.code.to_i
        retry_after = payload.dig('parameters', 'retry_after')
        retryable = error_code.to_i == 429 || error_code.to_i >= 500
        raise ApiError.new(error_code,
                           payload['description'] || 'Unknown Telegram API error',
                           retry_after: retry_after,
                           retryable: retryable)
      end
      payload['result']
    rescue JSON::ParserError
      raise ApiError.new(0, 'Invalid JSON/HTML proxy response', retryable: true)
    end

    def build_http(uri, read_timeout: nil)
      probe_timeout = RedmineTgChat::Configuration.proxy_probe_timeout
      open_timeout = [probe_timeout.to_i, 5].min
      effective_read_timeout = read_timeout.present? ? read_timeout.to_i : probe_timeout
      RedmineTgChat::Socks5HTTP.build_http(
        uri,
        proxy_url: @proxy_url,
        open_timeout: open_timeout,
        read_timeout: effective_read_timeout
      )
    end

    def escape_filename(filename)
      filename.to_s.gsub('\\', '_').gsub('"', '_').encode('UTF-8', invalid: :replace, undef: :replace)
    end
  end
end
