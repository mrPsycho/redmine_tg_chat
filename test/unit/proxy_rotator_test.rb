require File.expand_path('../test_helper', __dir__)

class ProxyRotatorTest < ActiveSupport::TestCase
  def setup
    TgChatProxyEntry.delete_all if TgChatProxyEntry.table_exists?
    TgChatProxyScan.delete_all if defined?(TgChatProxyScan) && TgChatProxyScan.table_exists?
  end

  def test_proxy_list_urls_fall_back_to_defaults
    RedmineTgChat::Configuration.stub(:setting, nil) do
      assert_equal [
        'https://raw.githubusercontent.com/iplocate/free-proxy-list/main/protocols/socks5.txt',
        'https://raw.githubusercontent.com/iplocate/free-proxy-list/main/all-proxies.txt'
      ], RedmineTgChat::Configuration.proxy_list_urls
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

  def test_sticky_reuse_and_rotate_only_on_transport_failure
    rotator = RedmineTgChat::ProxyRotator.new
    active = TgChatProxyEntry.create!(proxy_url: 'socks5h://1.2.3.4:1080', status: 'active', position: 1)

    yielded = []
    result = rotator.execute_with_rotation do |proxy_url|
      yielded << proxy_url
      'ok'
    end

    assert_equal 'ok', result
    assert_equal [active.proxy_url], yielded
    assert_not_nil active.reload.last_succeeded_at

    TgChatProxyEntry.delete_all
    active = TgChatProxyEntry.create!(proxy_url: 'socks5h://2.3.4.5:1080', status: 'active', position: 1)
    winner = TgChatProxyEntry.create!(proxy_url: 'socks5h://3.4.5.6:1080', status: 'unchecked', position: 2)

    rotator.stub(:find_working_proxy!, winner) do
      yielded = []
      result = rotator.execute_with_rotation do |proxy_url|
        yielded << proxy_url
        raise Errno::ECONNRESET if proxy_url == active.proxy_url
        'rotated-ok'
      end
      assert_equal 'rotated-ok', result
      assert_equal [active.proxy_url, winner.proxy_url], yielded
    end

    TgChatProxyEntry.delete_all
    active = TgChatProxyEntry.create!(proxy_url: 'http://4.5.6.7:8080', status: 'active', position: 1)

    assert_raises(RedmineTgChat::TelegramClient::ApiError) do
      rotator.execute_with_rotation do |_proxy_url|
        raise RedmineTgChat::TelegramClient::ApiError.new(400, 'Bad Request')
      end
    end
    assert_equal 'active', active.reload.status
  end
end
