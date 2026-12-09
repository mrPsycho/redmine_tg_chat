require 'json'
require 'net/http'
require 'securerandom'
require 'uri'

module RedmineTgChat
  class TelegramClient
    class ApiError < StandardError
      attr_reader :error_code, :description

      def initialize(error_code, description)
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

    def initialize(token = nil, api_base_url: nil, proxy_url: nil)
      @bot_token = (token.nil? ? RedmineTgChat::Configuration.bot_token : token).to_s
      configured_base_url = api_base_url.nil? ? RedmineTgChat::Configuration.api_base_url : api_base_url
      @api_base_url = configured_base_url.to_s.strip.sub(%r{/+\z}, '').presence || 'https://api.telegram.org'
      @proxy_url = proxy_url.nil? ? RedmineTgChat::Configuration.proxy_url : proxy_url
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

    def create_forum_topic(chat_id:, name:)
      api_request('createForumTopic', chat_id: chat_id, name: name.to_s.slice(0, 128))
    end

    def send_message(chat_id:, text:, message_thread_id: nil, parse_mode: 'HTML', disable_web_page_preview: true)
      params = { chat_id: chat_id, text: text.to_s, parse_mode: parse_mode,
                 disable_web_page_preview: disable_web_page_preview }
      params[:message_thread_id] = message_thread_id if message_thread_id
      api_request('sendMessage', params)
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
      http = build_http(uri)
      response = http.get(uri.request_uri)
      raise ApiError.new(response.code.to_i, "file download failed") unless response.is_a?(Net::HTTPSuccess)

      response.body
    rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNRESET, Errno::EPIPE, IOError, SocketError => e
      raise ApiError.new(0, "HTTP file download failed: #{e.class.name}")
    end

    def set_webhook(url:, secret_token:, allowed_updates: ['message'])
      api_request('setWebhook', url: url, secret_token: secret_token, allowed_updates: Array(allowed_updates))
    end

    def delete_webhook(drop_pending_updates: false)
      api_request('deleteWebhook', drop_pending_updates: drop_pending_updates)
    end

    def get_updates(offset: nil, timeout: 25, allowed_updates: ['message'])
      params = { timeout: timeout, allowed_updates: Array(allowed_updates) }
      params[:offset] = offset if offset
      api_request('getUpdates', params)
    end

    def set_my_commands(commands)
      api_request('setMyCommands', commands: Array(commands))
    end

    private

    def api_request(method_name, params = {})
      raise ApiError.new(401, 'Bot token is not configured') if @bot_token.blank?

      uri = URI("#{@api_base_url}/bot#{@bot_token}/#{method_name}")
      request = Net::HTTP::Post.new(uri)
      request['Content-Type'] = 'application/json'
      request.body = JSON.generate(params)
      response = perform_http(uri, request)
      parse_response(response)
    end

    def multipart_request(method_name, field_name, file_path, filename, content_type, fields)
      raise ApiError.new(401, 'Bot token is not configured') if @bot_token.blank?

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
      body.b << File.binread(file_path)
      body << "\r\n--#{boundary}--\r\n"
      request.body = body
      parse_response(perform_http(uri, request))
    end

    def perform_http(uri, request)
      http = build_http(uri)
      http.request(request)
    rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNRESET, Errno::EPIPE => e
      raise ApiError.new(0, "HTTP request failed: #{e.class.name}")
    end

    def parse_response(response)
      payload = JSON.parse(response.body)
      unless payload['ok']
        raise ApiError.new(payload['error_code'] || response.code.to_i,
                           payload['description'] || 'Unknown Telegram API error')
      end
      payload['result']
    rescue JSON::ParserError
      raise ApiError.new(response.code.to_i, 'Invalid JSON response from Telegram')
    end

    def build_http(uri)
      RedmineTgChat::Socks5HTTP.build_http(uri, proxy_url: @proxy_url)
    end

    def escape_filename(filename)
      filename.to_s.gsub('\\', '_').gsub('"', '_').encode('UTF-8', invalid: :replace, undef: :replace)
    end
  end
end
