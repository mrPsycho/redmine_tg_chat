require File.expand_path('../test_helper', __dir__)

class ProxyRotatorTest < ActiveSupport::TestCase
  def setup
    TgChatProxyEntry.delete_all if TgChatProxyEntry.table_exists?
    TgChatProxyScan.delete_all if defined?(TgChatProxyScan) && TgChatProxyScan.table_exists?
    RedmineTgChat::ProxyRotator.instance_variable_set(:@last_used_proxy_url, nil)
  end

  def test_proxy_list_urls_fall_back_to_defaults
    RedmineTgChat::Configuration.stub(:setting, nil) do
      assert_equal [
        'https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/socks5.txt',
        'https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/http.txt',
        'https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/protocols/socks5/data.txt',
        'https://cdn.jsdelivr.net/gh/proxifly/free-proxy-list@main/proxies/protocols/http/data.txt',
        'https://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/socks5.txt',
        'https://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/http.txt',
        'https://raw.githubusercontent.com/vakhov/fresh-proxy-list/master/https.txt'
      ], RedmineTgChat::Configuration.proxy_list_urls
    end
  end

  def test_legacy_saved_proxy_url_is_replaced_by_fresh_defaults
    RedmineTgChat::Configuration.stub(:setting, lambda { |key|
      if key == :proxy_list_urls
        'https://raw.githubusercontent.com/iplocate/free-proxy-list/refs/heads/main/all-proxies.txt'
      end
    }) do
      assert_includes RedmineTgChat::Configuration.proxy_list_urls,
                      'https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/socks5.txt'
    end
  end

  def test_all_proxies_scheme_parsing
    rotator = RedmineTgChat::ProxyRotator.new
    parsed = rotator.parse_proxy_list(<<~TXT, 'https://example.test/all-proxies.txt')
      socks5://1.2.3.4:1080
      http://2.3.4.5:8080
      https://3.4.5.6:8443
      socks4://4.5.6.7:1080
      # comment
    TXT

    assert_includes parsed, 'socks5h://1.2.3.4:1080'
    assert_includes parsed, 'http://2.3.4.5:8080'
    assert_includes parsed, 'https://3.4.5.6:8443'
    assert_not_includes parsed.join("\n"), 'socks4://'
  end

  def test_bare_proxy_scheme_inference
    rotator = RedmineTgChat::ProxyRotator.new

    socks = rotator.parse_proxy_list("1.2.3.4:1080\n", 'https://example.test/protocols/socks5.txt')
    https = rotator.parse_proxy_list("2.3.4.5:443\n", 'https://example.test/protocols/https.txt')
    http = rotator.parse_proxy_list("3.4.5.6:8080\n", 'https://example.test/protocols/http.txt')

    assert_equal ['socks5h://1.2.3.4:1080'], socks
    assert_equal ['https://2.3.4.5:443'], https
    assert_equal ['http://3.4.5.6:8080'], http
  end

  def test_find_working_proxy_reports_batched_results
    rotator = RedmineTgChat::ProxyRotator.new
    entries = [
      TgChatProxyEntry.create!(proxy_url: 'socks5h://alice:secret@1.2.3.4:1080', status: 'unchecked', position: 1),
      TgChatProxyEntry.create!(proxy_url: 'http://proxy.example:8080', status: 'unchecked', position: 2)
    ]
    batches = []

    rotator.stub(:probe_batch, [
      { success: true, elapsed: 0.12, duration_ms: 120, error: nil },
      { success: false, elapsed: 0.08, duration_ms: 80, error: Errno::ECONNREFUSED.new }
    ]) do
      winner = rotator.find_working_proxy!(force_rotate: true, on_batch: ->(batch) { batches << batch })
      assert_equal entries.first, winner
    end

    assert_equal 'ok', batches.first.first['status']
    assert_equal 'failed', batches.first.second['status']
    assert_equal 120, batches.first.first['duration_ms']
    assert_includes batches.first.first['proxy_url'], '***@'
  end

  def test_proxy_scan_append_and_status_helpers
    if TgChatProxyScan.table_exists?
      scan = TgChatProxyScan.create!(status: 'running', max_candidates: 40, started_at: Time.current, processed_log: '[]')
      scan.append_processed!([
        { 'proxy_url' => 'socks5h://***@1.2.3.4:1080', 'status' => 'ok', 'error' => nil, 'duration_ms' => 100 }
      ])
      assert_equal 1, scan.reload.scanned_count
      assert_equal 1, scan.processed_entries.length
      assert_equal 'running', scan.as_status_json[:status]

      scan.update!(started_at: 10.minutes.ago)
      assert scan.stale_running?
      assert_equal scan, TgChatProxyScan.latest_active_or_recent
      assert_equal 'failed', scan.reload.status
    end
  end

  def test_find_working_proxy_allows_blank_bot_token
    rotator = RedmineTgChat::ProxyRotator.new(bot_token: '')
    assert_not_equal 'Bot token is not configured',
                     rotator.instance_variable_get(:@last_scan_error)
    rotator.stub(:probe_proxy, false) do
      assert_nil rotator.find_working_proxy!(force_rotate: true)
    end
    assert_not_equal 'Bot token is not configured', rotator.last_scan_error
  end

  def test_refresh_lists_reports_source_fetch_failures
    rotator = RedmineTgChat::ProxyRotator.new

    RedmineTgChat::Configuration.stub(:proxy_list_urls, [
      'https://example.test/missing.txt'
    ]) do
      rotator.stub(:fetch_url, nil) do
        result = rotator.refresh_lists!
        assert_equal 0, result[:fetched_sources]
        assert_equal 1, result[:errors].length
        assert_includes result[:errors].first, 'missing.txt'
      end
    end
  end

  def test_empty_refresh_reports_no_usable_proxies
    rotator = RedmineTgChat::ProxyRotator.new(bot_token: '123456:test')

    RedmineTgChat::Configuration.stub(:proxy_list_urls, [
      'https://example.test/empty.txt'
    ]) do
      rotator.stub(:fetch_url, '') do
        assert_nil rotator.find_working_proxy!(force_rotate: true)
        assert_equal 'Proxy lists fetched, but contained no usable proxies', rotator.last_scan_error
      end
    end
  end

  def test_round_robin_interleaves_proxy_sources
    rotator = RedmineTgChat::ProxyRotator.new(bot_token: '123456:test')
    source_candidates = [
      ['https://example.test/socks.txt', %w[socks1 socks2 socks3]],
      ['https://example.test/http.txt', %w[http1 http2 http3]]
    ]

    interleaved = rotator.send(:round_robin_interleave, source_candidates)
    assert_equal [
      ['socks1', 'https://example.test/socks.txt'],
      ['http1', 'https://example.test/http.txt'],
      ['socks2', 'https://example.test/socks.txt'],
      ['http2', 'https://example.test/http.txt']
    ], interleaved.first(4)
  end

  def test_in_memory_proxy_scan_store
    scan = RedmineTgChat::InMemoryProxyScanStore.create_running!(max_candidates: 40)
    assert_equal 'running', scan.status
    scan.append_processed!([{ 'status' => 'failed', 'proxy_url' => 'http://example.test:80' }])
    scan.mark_succeeded!('socks5h://example.test:1080')

    payload = scan.as_status_json
    assert_equal 'completed', payload[:status]
    assert_equal 1, payload[:scanned_count]
    assert_equal 'socks5h://example.test:1080', payload[:found_proxy]
  end

  def test_active_job_override_keys_are_normalized
    job = TgChatFindProxyJob.new
    normalized = job.send(:normalize_overrides, {
      proxy_list_urls: 'https://example.test/list.txt',
      proxy_probe_timeout: 3,
      proxy_scan_max_candidates: 40,
      bot_token_encrypted: 'encrypted-token'
    })

    assert_equal 'https://example.test/list.txt', normalized['proxy_list_urls']
    assert_equal 3, normalized['proxy_probe_timeout']
    assert_equal 40, normalized['proxy_max_candidates_per_scan']
    assert_equal 'encrypted-token', normalized['bot_token_encrypted']
  end

  def test_http_build_sets_all_proxy_timeout_values
    uri = URI.parse('https://api.telegram.org/bot123/getMe')
    http = RedmineTgChat::Socks5HTTP.build_http(
      uri,
      proxy_url: 'http://127.0.0.1:8080',
      open_timeout: 3,
      read_timeout: 3
    )

    assert_equal 3, http.open_timeout
    assert_equal 3, http.read_timeout
    assert_equal 3, http.write_timeout
    assert_equal 3, http.ssl_timeout
  end

  def test_socks5_read_tarpit_times_out
    left, right = Socket.pair(Socket::AF_UNIX, Socket::SOCK_STREAM, 0)
    deadline = RedmineTgChat::Socks5HTTP.tunnel_deadline(0.05, 0.05)

    assert_raises(Net::OpenTimeout) do
      RedmineTgChat::Socks5HTTP.read_exact(left, 2, deadline)
    end
  ensure
    left&.close
    right&.close
  end

  def test_blank_token_probe_accepts_genuine_telegram_auth_error_only
    rotator = RedmineTgChat::ProxyRotator.new(bot_token: '')
    response401 = Struct.new(:body).new('{"ok":false,"error_code":401,"description":"Unauthorized"}')
    response502 = Struct.new(:body).new('{"ok":false,"error_code":502,"description":"Bad Gateway"}')
    responseHtml = Struct.new(:body).new('<html>407 Proxy Authentication Required</html>')

    response401.define_singleton_method(:is_a?) do |klass|
      klass == Net::HTTPUnauthorized || super(klass)
    end
    response401.define_singleton_method(:request_uri) { '/' }

    client = Object.new
    client.define_singleton_method(:get) { |_path| response401 }
    client.define_singleton_method(:started?) { false }
    rotator.stub(:probe_proxy, false) {}

    fakehttp = Object.new
    fakehttp.define_singleton_method(:get) { |_path| response401 }
    fakehttp.define_singleton_method(:started?) { false }
    RedmineTgChat::Socks5HTTP.stub(:build_http, fakehttp) do
      assert_equal true, rotator.send(:probe_proxy, 'http://127.0.0.1:8080')
    end

    RedmineTgChat::Socks5HTTP.stub(:build_http, response502_http = Object.new) do
      response502_http.define_singleton_method(:get) { |_path| response502 }
      response502_http.define_singleton_method(:started?) { false }
      assert_equal false, rotator.send(:probe_proxy, 'http://127.0.0.1:8080')
    end
  end

  def test_tableless_configuration_reads_fallback_proxy
    RedmineTgChat::Configuration.stub(:proxy_rotation_enabled?, true) do
      RedmineTgChat::Configuration.stub(:setting, lambda { |key|
        key == :proxy_url ? 'socks5h://127.0.0.1:1080' : nil
      }) do
        if defined?(TgChatProxyEntry)
          TgChatProxyEntry.stub(:table_exists?, false) do
            assert_equal 'socks5h://127.0.0.1:1080',
                         RedmineTgChat::Configuration.proxy_url
          end
        end
      end
    end
  end

  def test_in_memory_scan_reader_parity_and_stale_expiration
    scan = RedmineTgChat::InMemoryProxyScanStore.create_running!(max_candidates: 40)
    assert_equal 40, scan.total_candidates
    assert_equal 0, scan.checked_candidates
    assert_nil scan.working_proxy_url
    assert_equal [], scan.processed_proxies
    assert_nil scan.error_message
    assert_not_nil scan.started_at
    assert_not_nil scan.updated_at

    mutex = RedmineTgChat::InMemoryProxyScanStore.instance_variable_get(:@mutex)
    scans = RedmineTgChat::InMemoryProxyScanStore.instance_variable_get(:@scans)
    mutex.synchronize { scans[scan.id]['updated_at'] = 10.minutes.ago }
    scan.expire_if_stale!
    assert_equal 'failed', scan.status
    assert_equal 'Proxy scan timed out', scan.error_message
  end

  def test_proxy_transport_error_classification
    rotator = RedmineTgChat::ProxyRotator.new

    assert rotator.proxy_transport_error?(Net::OpenTimeout.new('timed out'))
    assert rotator.proxy_transport_error?(Errno::ECONNRESET.new)
    assert rotator.proxy_transport_error?(RedmineTgChat::Socks5HTTP::ProxyError.new('failed'))

    api_400 = RedmineTgChat::TelegramClient::ApiError.new(400, 'Bad Request')
    api_403 = RedmineTgChat::TelegramClient::ApiError.new(403, 'Forbidden')
    invalid_json = RedmineTgChat::TelegramClient::ApiError.new(0, 'Invalid JSON response from Telegram')

    assert_not rotator.proxy_transport_error?(api_400)
    assert_not rotator.proxy_transport_error?(api_403)
    assert rotator.proxy_transport_error?(invalid_json)
  end

  def test_consecutive_requests_rotate_across_working_pool
    rotator = RedmineTgChat::ProxyRotator.new
    first = TgChatProxyEntry.create!(proxy_url: 'socks5h://1.2.3.4:1080', status: 'active', position: 1)
    second = TgChatProxyEntry.create!(proxy_url: 'http://2.3.4.5:8080', status: 'active', position: 2)
    third = TgChatProxyEntry.create!(proxy_url: 'https://3.4.5.6:8443', status: 'active', position: 3)

    yielded = 4.times.map { rotator.checkout_next_working_proxy! }
    assert_equal [first.proxy_url, second.proxy_url, third.proxy_url, first.proxy_url], yielded
  end

  def test_single_active_proxy_discovers_next_unchecked_proxy
    rotator = RedmineTgChat::ProxyRotator.new
    first = TgChatProxyEntry.create!(proxy_url: 'socks5h://1.2.3.4:1080', status: 'active', position: 1)
    second = TgChatProxyEntry.create!(proxy_url: 'http://2.3.4.5:8080', status: 'unchecked', position: 2)

    assert_equal first.proxy_url, rotator.checkout_next_working_proxy!
    rotator.stub(:find_working_proxy!, ->(*) {
      second.update_columns(status: 'active', last_succeeded_at: Time.current, updated_at: Time.current)
      second
    }) do
      assert_equal second.proxy_url, rotator.checkout_next_working_proxy!(exclude: [first.proxy_url])
    end
  end

  def test_stale_active_proxy_is_revalidated_and_refreshes_lists
    rotator = RedmineTgChat::ProxyRotator.new
    stale = TgChatProxyEntry.create!(proxy_url: 'socks5h://1.2.3.4:1080',
                                     status: 'active', position: 1)
    stale.update_columns(updated_at: 30.minutes.ago)
    refreshed = false

    rotator.stub(:refresh_lists!, -> {
      refreshed = true
      { fetched_sources: 1, added: 0, candidate_count: 1, errors: [] }
    }) do
      rotator.stub(:probe_batch, [ { success: true, elapsed: 0.1, duration_ms: 100, error: nil } ]) do
        winner = rotator.find_working_proxy!(force_rotate: false)
        assert_equal stale.proxy_url, winner.proxy_url
        assert refreshed
        assert_equal 'active', stale.reload.status
      end
    end
  end

  def test_rotation_enabled_does_not_expose_saved_fallback_as_active
    TgChatProxyEntry.delete_all
    RedmineTgChat::Configuration.stub(:proxy_rotation_enabled?, true) do
      RedmineTgChat::Configuration.stub(:setting, lambda { |key|
        key == :proxy_url ? 'http://127.0.0.1:8080' : nil
      }) do
        assert_nil RedmineTgChat::Configuration.proxy_url
        assert_nil RedmineTgChat::Configuration.active_proxy_url
      end
    end
  end

  def test_low_active_pool_enqueues_only_when_scan_is_not_running
    active = TgChatProxyEntry.create!(proxy_url: 'socks5h://1.2.3.4:1080',
                                      status: 'active', position: 1)
    active.update_columns(updated_at: Time.current)
    rotator = RedmineTgChat::ProxyRotator.new

    rotator.stub(:find_working_proxy!, active) do
      rotator.send(:enqueue_replenishment_scan_if_needed)
      assert_equal 1, TgChatProxyScan.where(status: 'running').count
    end
  end

  def test_manual_static_proxy_remains_available_when_rotation_disabled
    RedmineTgChat::Configuration.stub(:proxy_rotation_enabled?, false) do
      RedmineTgChat::Configuration.stub(:setting, lambda { |key|
        key == :proxy_url ? 'http://127.0.0.1:8080' : nil
      }) do
        assert_equal 'http://127.0.0.1:8080', RedmineTgChat::Configuration.proxy_url
      end
    end
  end

  def test_proxy_keeper_is_not_started_in_non_web_test_process
    assert_not RedmineTgChat.web_server_process?

    Thread.stub(:new, ->(*_args) { flunk 'keeper thread must not start in tests' }) do
      RedmineTgChat.ensure_proxy_keeper_started
    end
  end

  def test_proxy_keeper_tracks_pid_instead_of_environment
    RedmineTgChat.instance_variable_set(:@proxy_keeper_pid, 1234)
    RedmineTgChat.stub(:web_server_process?, true) do
      Process.stub(:pid, 5678) do
        Thread.stub(:new, ->(*) { Object.new }) do
          RedmineTgChat.ensure_proxy_keeper_started
        end
      end
    end
    assert_equal 5678, RedmineTgChat.instance_variable_get(:@proxy_keeper_pid)
  end
end
