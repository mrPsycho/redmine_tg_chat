require_relative '../test_helper'
require 'tmpdir'

class BackgroundPollerTest < ActiveSupport::TestCase
  class FakeClient
    attr_reader :get_updates_calls, :deleted_webhook

    def initialize(updates: [], error: nil)
      @updates = updates
      @error = error
      @get_updates_calls = []
      @deleted_webhook = []
    end

    def delete_webhook(drop_pending_updates: false)
      @deleted_webhook << drop_pending_updates
      true
    end

    def set_my_commands(_commands)
      true
    end

    def get_me
      { 'username' => 'example_redmine_tg_bot' }
    end

    def get_updates(offset:, timeout:, allowed_updates:)
      @get_updates_calls << { offset: offset, timeout: timeout, allowed_updates: allowed_updates }
      raise @error if @error
      @updates
    end
  end

  def setup
    @tmpdir = Dir.mktmpdir('tg-chat-poller')
  end

  def teardown
    FileUtils.remove_entry(@tmpdir) if File.exist?(@tmpdir)
  end

  def test_single_iteration_processes_updates_and_persists_next_offset
    fake = FakeClient.new(updates: [{ 'update_id' => 41 }, { 'update_id' => 42 }])
    poller = RedmineTgChat::BackgroundPoller.new(client: fake, root: Pathname.new(@tmpdir), logger: Rails.logger)

    RedmineTgChat::Configuration.stub(:polling_enabled?, true) do
      RedmineTgChat::Configuration.stub(:bot_token, '123456:test') do
        RedmineTgChat::InboundHandler.stub(:process_update, nil) do
          poller.write_offset(40)
          assert_equal 2, poller.poll_once
        end
      end
    end

    assert_equal 43, poller.read_offset
    assert_equal 10, fake.get_updates_calls.first[:timeout]
  end

  def test_bad_update_advances_offset_without_wedging_queue
    fake = FakeClient.new(updates: [{ 'update_id' => 77 }])
    poller = RedmineTgChat::BackgroundPoller.new(client: fake, root: Pathname.new(@tmpdir), logger: Rails.logger)

    RedmineTgChat::Configuration.stub(:polling_enabled?, true) do
      RedmineTgChat::Configuration.stub(:bot_token, '123456:test') do
        RedmineTgChat::InboundHandler.stub(:process_update, ->(*) { raise 'bad update' }) do
          poller.stub(:sleep, nil) do
            poller.poll_once
          end
        end
      end
    end

    assert_equal 78, poller.read_offset
  end

  def test_409_conflict_cleans_up_webhook_without_dropping_pending_updates
    error = RedmineTgChat::TelegramClient::ApiError.new(409, 'Conflict: terminated by other getUpdates request')
    fake = FakeClient.new(error: error)
    poller = RedmineTgChat::BackgroundPoller.new(client: fake, root: Pathname.new(@tmpdir), logger: Rails.logger)

    RedmineTgChat::Configuration.stub(:polling_enabled?, true) do
      RedmineTgChat::Configuration.stub(:bot_token, '123456:test') do
        poller.stub(:sleep, nil) do
          assert_equal 0, poller.poll_once
        end
      end
    end

    assert_includes fake.deleted_webhook, false
  end

  def test_nonblocking_flock_prevents_second_holder
    first = RedmineTgChat::BackgroundPoller.new(root: Pathname.new(@tmpdir))
    second = RedmineTgChat::BackgroundPoller.new(root: Pathname.new(@tmpdir))

    assert first.acquire_lock!
    assert_not second.acquire_lock!
  ensure
    first&.release_lock!
    second&.release_lock!
  end

  def test_activate_syncs_bot_username_from_get_me
    fake = FakeClient.new
    poller = RedmineTgChat::BackgroundPoller.new(client: fake, root: Pathname.new(@tmpdir), logger: Rails.logger)

    Setting.plugin_redmine_tg_chat = { 'bot_username' => 'stale_bot_username' }
    poller.activate!

    assert_equal 'example_redmine_tg_bot', RedmineTgChat::Configuration.bot_username
  end

  def test_atomic_offset_file_is_read_back
    poller = RedmineTgChat::BackgroundPoller.new(root: Pathname.new(@tmpdir))
    poller.write_offset(1234)

    assert_equal 1234, poller.read_offset
  end
end
