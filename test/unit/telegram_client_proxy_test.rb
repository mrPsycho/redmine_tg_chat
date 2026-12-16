require File.expand_path('../test_helper', __dir__)

class TelegramClientProxyTest < ActiveSupport::TestCase
  class MockSocket
    attr_reader :written

    def initialize(response)
      @response = response.b
      @written = ''.b
    end

    def write(data)
      @written << data
      data.bytesize
    end

    def read(length)
      return ''.b if @response.empty? || length <= 0

      @response.slice!(0, length)
    end

    def close
    end
  end

  def test_proxy_url_parsing
    http = RedmineTgChat::Socks5HTTP.parse_proxy('http://alice:p%40ss@example.test:8080')
    assert_equal 'http', http.scheme
    assert_equal 'alice', http.user
    assert_equal 'p@ss', http.password
    assert_equal 8080, http.port

    assert_equal 'https', RedmineTgChat::Socks5HTTP.parse_proxy('https://example.test').scheme
    assert_equal 443, RedmineTgChat::Socks5HTTP.parse_proxy('https://example.test').port
    assert_equal 'socks5', RedmineTgChat::Socks5HTTP.parse_proxy('socks5://example.test').scheme
    assert_equal 'socks5h', RedmineTgChat::Socks5HTTP.parse_proxy('socks5h://example.test').scheme
    assert_nil RedmineTgChat::Socks5HTTP.parse_proxy('')
    assert_raises(ArgumentError) { RedmineTgChat::Socks5HTTP.parse_proxy('ftp://example.test') }
  end

  def test_masked_proxy_url
    masked = RedmineTgChat::Socks5HTTP.masked_proxy_url('socks5h://alice:p%40ss@proxy.example:1081')
    assert_equal 'socks5h://***@proxy.example:1081', masked

    RedmineTgChat::Configuration.stub(:active_proxy_url, 'https://alice:secret@proxy.example:8443') do
      assert_equal 'https://***@proxy.example:8443', RedmineTgChat::Configuration.masked_proxy_url
    end
  end

  def test_explicit_proxy_url_is_used_without_rotation
    client = RedmineTgChat::TelegramClient.new(proxy_url: 'socks5h://alice:secret@proxy.example:1080')

    assert_equal 'socks5h://alice:secret@proxy.example:1080', client.instance_variable_get(:@proxy_url)
    assert_equal false, client.instance_variable_get(:@use_proxy_rotation)
  end

  def test_rotating_client_checks_out_different_proxy_for_each_request
    proxies = ['socks5h://1.2.3.4:1080', 'http://2.3.4.5:8080']
    RedmineTgChat::Configuration.stub(:proxy_rotation_enabled?, true) do
      RedmineTgChat::Configuration.stub(:proxy_url, nil) do
        rotator = RedmineTgChat::ProxyRotator.new(bot_token: '123456:test')
        yielded = []
        rotator.stub(:checkout_next_working_proxy!, -> { proxies.shift }) do
          2.times do
            yielded << rotator.checkout_next_working_proxy!
          end
        end
        assert_equal ['socks5h://1.2.3.4:1080', 'http://2.3.4.5:8080'], yielded
      end
    end
  end

  def test_send_message_retries_across_five_proxy_failures
    proxies = 5.times.map { |i| "http://proxy#{i + 1}.test:8080" }
    proxies.each_with_index do |proxy_url, index|
      TgChatProxyEntry.create!(proxy_url: proxy_url, status: 'active', position: index + 1)
    end

    rotator = RedmineTgChat::ProxyRotator.new(bot_token: '123456:test')
    yielded = []
    clients = [
      Net::OpenTimeout.new('P1 timeout'),
      Net::HTTPBadResponse.new('P2 502'),
      RedmineTgChat::TelegramClient::ApiError.new(403, '<html>proxy forbidden</html>', retryable: true),
      RedmineTgChat::TelegramClient::ApiError.new(504, 'Bad Gateway', retryable: true),
      nil
    ]

    rotator.stub(:ensure_working_proxy_pool_before_request!, nil) do
      rotator.stub(:checkout_next_working_proxy!, ->(*) { proxies.fetch(yielded.length) }) do
        result = rotator.execute_with_rotation do |proxy_url|
          yielded << proxy_url
          failure = clients.fetch(yielded.length - 1)
          raise failure if failure
          { 'message_id' => 777 }
        end
        assert_equal 777, result['message_id']
        assert_equal proxies, yielded
      end
    end
  end

  def test_tableless_round_robin_is_p1_p2_p3_p1
    mutex = RedmineTgChat::ProxyRotator.instance_variable_get(:@mutex)
    mutex.synchronize do
      RedmineTgChat::ProxyRotator.instance_variable_set(:@working_pool, [])
      RedmineTgChat::ProxyRotator.instance_variable_set(:@last_used_proxy_url, nil)
      RedmineTgChat::ProxyRotator.instance_variable_set(:@cursor, 0)
    end
    proxies = ['socks5h://1.2.3.4:1080', 'http://2.3.4.5:8080', 'https://3.4.5.6:8443']
    proxies.each { |proxy| RedmineTgChat::ProxyRotator.record_working_proxy(proxy) }

    sequence = 4.times.map do
      RedmineTgChat::ProxyRotator.next_tableless_proxy
    end
    assert_equal [proxies[0], proxies[1], proxies[2], proxies[0]], sequence
  end

  def test_socks5_no_auth_ipv4_handshake
    proxy = RedmineTgChat::Socks5HTTP.parse_proxy('socks5://proxy.example:1080')
    socket = MockSocket.new("\x05\x00\x05\x00\x00\x01\xC0\x00\x02\x01\x23\x45".b)

    RedmineTgChat::Socks5HTTP.socks_handshake(socket, proxy, '192.0.2.1', 443)

    assert_equal "\x05\x01\x00\x05\x01\x00\x01\xC0\x00\x02\x01\x01\xBB".b,
                 socket.written
  end

  def test_socks5_username_password_domain_handshake
    proxy = RedmineTgChat::Socks5HTTP.parse_proxy('socks5://alice:p%40ss@proxy.example:1080')
    socket = MockSocket.new("\x05\x02\x01\x00\x05\x00\x00\x03\x0Dproxy.example\x01\xBB".b)

    RedmineTgChat::Socks5HTTP.socks_handshake(socket, proxy, 'example.org', 443)

    assert_includes socket.written.b, "\x05\x02\x00\x02".b
    assert_includes socket.written.b, "\x01\x05alice\x04p@ss".b
    assert_includes socket.written.b, "\x05\x01\x00\x03\x0Bexample.org\x01\xBB".b
  end

  def test_socks5h_always_uses_domain_atyp
    proxy = RedmineTgChat::Socks5HTTP.parse_proxy('socks5h://proxy.example:1080')
    socket = MockSocket.new("\x05\x00\x05\x00\x00\x03\x0Dproxy.example\x01\xBB".b)

    RedmineTgChat::Socks5HTTP.socks_handshake(socket, proxy, '8.8.8.8', 443)

    assert_includes socket.written.b,
                    "\x05\x01\x00\x03\x07\x38.8.8.8\x01\xBB".b
  end

  def test_multipart_body_is_cached_for_proxy_retries
    require 'tempfile'
    file = Tempfile.new(['telegram', '.png'])
    file.binmode
    file.write('PNG-data')
    file.close

    client = RedmineTgChat::TelegramClient.new('123456:test', proxy_url: 'http://proxy.example:8080')
    request = nil

    client.stub(:perform_http, ->(_uri, built_request, read_timeout: nil) {
      request = built_request
      Struct.new(:body, :code).new('{"ok":true,"result":{"message_id":1}}', '200')
    }) do
      result = client.send_document(chat_id: '-1001', file_path: file.path,
                                    filename: 'image.png', content_type: 'image/png')
      assert_equal 1, result['message_id']
      assert_includes request.body, 'PNG-data'
      assert_includes request.body, 'image.png'
    end
  ensure
    file&.close!
  end

  def test_credential_redaction
    message = 'failed: http://alice:p%40ss@proxy.example:8080 and 123456:secret'
    redacted = RedmineTgChat::Socks5HTTP.redact_credentials(message)
    refute_includes redacted, 'alice'
    refute_includes redacted, 'p%40ss'

    error = RedmineTgChat::TelegramClient::ApiError.new(0, 'failed via socks5://alice:secret@proxy.example:1080')
    refute_includes error.message, 'alice'
    refute_includes error.message, 'secret@'
  end

  def test_get_updates_uses_read_timeout_above_long_poll_timeout
    client = RedmineTgChat::TelegramClient.new('123456:test', proxy_url: 'socks5h://proxy.example:1080')
    http = client.send(:build_http, URI.parse('https://api.telegram.org/bot123/getUpdates'), read_timeout: 25)

    assert_operator http.read_timeout, :>, 10
    assert_equal 25, http.read_timeout
  end

  def test_mutating_json_request_uses_read_timeout_beyond_proxy_probe
    client = RedmineTgChat::TelegramClient.new('123456:test', proxy_url: 'socks5h://proxy.example:1080')
    RedmineTgChat::Configuration.stub(:proxy_probe_timeout, 3) do
      http = client.send(:build_http, URI.parse('https://api.telegram.org/bot123/sendMessage'), read_timeout: 20)
      assert_equal 20, http.read_timeout
      assert_operator http.open_timeout, :<=, 5
    end
  end

  def test_delete_webhook_keeps_pending_updates_by_default
    client = RedmineTgChat::TelegramClient.new('123456:test', proxy_url: 'http://proxy.example:8080')
    request = nil

    client.stub(:perform_http, ->(_uri, built_request, read_timeout: nil) {
      request = built_request
      Struct.new(:body, :code).new('{"ok":true,"result":true}', '200')
    }) do
      assert_equal true, client.delete_webhook(drop_pending_updates: false)
      payload = JSON.parse(request.body)
      assert_equal false, payload['drop_pending_updates']
    end
  end

  def test_edit_forum_topic_truncates_name
    client = RedmineTgChat::TelegramClient.new('123456:test', proxy_url: 'http://proxy.example:8080')
    request = nil

    client.stub(:perform_http, ->(_uri, built_request, read_timeout: nil) {
      request = built_request
      Struct.new(:body, :code).new('{"ok":true,"result":true}', '200')
    }) do
      name = 'demo/42: ' + ('x' * 140)
      assert_equal true, client.edit_forum_topic(chat_id: '-1001', message_thread_id: 100, name: name)
      payload = JSON.parse(request.body)
      assert_equal 128, payload['name'].length
    end
  end

  def test_http_proxy_http_builder
    uri = URI.parse('http://api.example.test/send')
    http = RedmineTgChat::Socks5HTTP.build_http(uri,
                                               proxy_url: 'http://alice:p%40ss@proxy.example:3128')
    assert_instance_of Net::HTTP, http
    assert_equal 'proxy.example', http.instance_variable_get(:@proxy_address)
  end
end
