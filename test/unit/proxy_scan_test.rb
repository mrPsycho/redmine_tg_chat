require_relative '../test_helper'

class ProxyScanTest < ActiveSupport::TestCase
  class FakeRotator
    attr_reader :last_scan_error

    def initialize(proxy_url)
      @proxy_url = proxy_url
      @last_scan_error = nil
    end

    def find_working_proxy!(force_rotate:, on_batch:)
      on_batch.call([
        {
          'proxy_url' => 'http://127.0.0.1:8080',
          'status' => 'ok',
          'error' => nil,
          'duration_ms' => 5
        }
      ])
      @proxy_url
    end
  end

  def setup
    RedmineTgChat::InMemoryProxyScanStore.instance_variable_get(:@scans)
                                            .clear rescue nil
  end

  def test_find_proxy_job_accepts_symbol_and_string_overrides_tableless
    scan = RedmineTgChat::InMemoryProxyScanStore.create_running!(max_candidates: 40)
    rotator = FakeRotator.new('socks5h://127.0.0.1:1080')

    TgChatProxyScan.stub(:table_exists?, false) do
      RedmineTgChat::ProxyRotator.stub(:new, rotator) do
        TgChatFindProxyJob.new.perform(
          scan.id,
          {
            proxy_list_urls: ['https://example.test/list.txt'],
            proxy_probe_timeout: 3,
            proxy_scan_max_candidates: 40,
            bot_token_encrypted: nil
          }
        )
      end
    end

    completed = RedmineTgChat::InMemoryProxyScanStore.find(scan.id)
    assert_equal 'completed', completed.status
    assert_equal 'socks5h://127.0.0.1:1080', completed.working_proxy_url
    assert_equal 1, completed.checked_candidates
  end
end
