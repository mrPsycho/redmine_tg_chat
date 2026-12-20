require_relative '../test_helper'
require 'tmpdir'
require 'json'
require 'fileutils'

class HistoryImporterTest < ActiveSupport::TestCase
  def write_export
    dir = Dir.mktmpdir('tg-history')
    data = {
      'id' => 1234567890,
      'type' => 'public_supergroup',
      'name' => 'Test Chat',
      'messages' => [
        { 'id' => 100, 'type' => 'service', 'date' => '2026-01-01T10:00:00Z', 'action' => 'topic_created', 'title' => 'Initial topic' },
        { 'id' => 101, 'type' => 'message', 'date' => '2026-01-01T10:01:00Z', 'reply_to_message_id' => 100,
          'from' => 'Alice', 'from_id' => 'user1', 'text' => 'service check warning' },
        { 'id' => 102, 'type' => 'message', 'date' => '2026-01-01T10:02:00Z', 'reply_to_message_id' => 101,
          'from' => 'Bob', 'from_id' => 'user2', 'text' => [{ 'text' => 'service' }, { 'text' => ' ok' }] },
        { 'id' => 103, 'type' => 'service', 'date' => '2026-01-02T10:00:00Z', 'reply_to_message_id' => 100,
          'action' => 'topic_edit', 'new_title' => 'Renamed topic' },
        { 'id' => 104, 'type' => 'service', 'date' => '2026-01-02T11:00:00Z', 'reply_to_message_id' => 100,
          'action' => 'topic_edit' },
        { 'id' => 200, 'type' => 'service', 'date' => '2026-01-03T10:00:00Z', 'action' => 'topic_created', 'title' => 'Open topic' },
        { 'id' => 201, 'type' => 'message', 'date' => '2026-01-03T10:01:00Z', 'reply_to_message_id' => 200,
          'from' => 'Carol', 'from_id' => 'user3', 'text' => 'still open' }
      ]
    }
    path = File.join(dir, 'result.json')
    File.write(path, JSON.generate(data))
    [dir, path]
  end

  def test_parse_desktop_export_topic_toggle_and_nested_replies
    dir, path = write_export
    parsed = RedmineTgChat::HistoryImporter.parse_export(path)

    assert_equal '-1001234567890', parsed[:chat_id]
    assert_equal 2, parsed[:topics].length

    topic = parsed[:topics].find { |item| item[:thread_id] == 100 }
    assert topic[:closed]
    assert_equal 'Renamed topic', topic[:title]
    assert_equal 2, topic[:messages].length
    assert_equal 'service check warning', topic[:messages].first[:text]
    assert_equal 'service ok', topic[:messages].last[:text]

    open_topic = parsed[:topics].find { |item| item[:thread_id] == 200 }
    assert_not open_topic[:closed]
  ensure
    FileUtils.remove_entry(dir) if dir && File.exist?(dir)
  end

  def test_todo_list_sticker_and_title_overrides
    dir = Dir.mktmpdir('tg-history-rich')
    data = {
      'id' => 1234567890,
      'type' => 'private_supergroup',
      'name' => 'Test Chat',
      'messages' => [
        { 'id' => 4, 'type' => 'service', 'date' => '2026-01-01T10:00:00Z', 'action' => 'topic_created', 'title' => 'x' },
        { 'id' => 5, 'type' => 'message', 'date' => '2026-01-01T10:01:00Z', 'reply_to_message_id' => 4,
          'from' => 'Dave', 'from_id' => 'user1001', 'text' => '',
          'todo_list' => { 'title' => 'Release checklist', 'answers' => [{ 'text' => 'Run migrations' }] } },
        { 'id' => 6, 'type' => 'message', 'date' => '2026-01-01T10:02:00Z', 'reply_to_message_id' => 4,
          'from' => 'Eve', 'from_id' => 'user1002', 'text' => '',
          'media_type' => 'sticker', 'sticker_emoji' => '🫡', 'file' => 'stickers/sticker.webp' }
      ]
    }
    FileUtils.mkdir_p(File.join(dir, 'stickers'))
    File.write(File.join(dir, 'stickers', 'sticker.webp'), 'fake')
    path = File.join(dir, 'result.json')
    File.write(path, JSON.generate(data))

    parsed = RedmineTgChat::HistoryImporter.parse_export(
      path,
      closed_thread_ids: [4],
      title_overrides: { 4 => 'Overridden topic title' }
    )
    topic = parsed[:topics].first
    assert_equal 'Overridden topic title', topic[:title]
    assert topic[:closed]
    assert_includes topic[:messages][0][:text], 'Release checklist'
    assert_includes topic[:messages][0][:text], 'Run migrations'
    assert_equal '[Sticker 🫡]', topic[:messages][1][:text]
    assert_nil topic[:messages][1][:media_rel_path]
    assert_equal '[Sticker]', RedmineTgChat::HistoryImporter.sanitize_db_text('[Sticker 🫡]', strip_4byte: true)
    assert_equal '[Emoji]', RedmineTgChat::HistoryImporter.sanitize_db_text('🫣', strip_4byte: true, fallback: '[Emoji]')
  ensure
    FileUtils.remove_entry(dir) if dir && File.exist?(dir)
  end

  def test_explicit_closed_thread_override_and_dry_run_skip_existing
    dir, path = write_export
    parsed_topic = RedmineTgChat::HistoryImporter.parse_export(path, closed_thread_ids: [200])
    assert parsed_topic[:topics].find { |item| item[:thread_id] == 200 }[:closed]

    project = Struct.new(:trackers, :identifier).new([
      Struct.new(:name).new('Task')
    ], 'demo')
    tracker = project.trackers.first

    closed_status = Struct.new(:name, :is_closed).new('Closed', true)
    open_status = Struct.new(:name, :is_closed).new('New', false)

    class << closed_status
      attr_accessor :id
    end
    class << open_status
      attr_accessor :id
    end

    IssueStatus.stub(:find_by, ->(**args) { args[:is_closed] ? closed_status : open_status }) do
      IssueStatus.stub(:where, [closed_status]) do
        Project.stub(:find_by!, project) do
          project.define_singleton_method(:trackers) { [tracker] }
          TgChatIssueTopic.stub(:find_by_topic, Struct.new(:id).new(99)) do
            summary = RedmineTgChat::HistoryImporter.import_closed_topics!(
              json_path: path,
              project_identifier: 'demo',
              dry_run: true,
              closed_thread_ids: [100, 200]
            )
            assert_equal 2, summary[:closed_topics_count]
            assert_equal 2, summary[:skipped_existing]
            assert_empty summary[:to_import]
          end
        end
      end
    end
  ensure
    FileUtils.remove_entry(dir) if dir && File.exist?(dir)
  end
end
