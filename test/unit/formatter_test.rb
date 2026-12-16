require_relative '../test_helper'

class FormatterTest < ActiveSupport::TestCase
  IssueStruct = Struct.new(:id, :subject, :author, :project, :tracker, :status, :priority,
                           :assigned_to, :description, keyword_init: true)

  def test_topic_title_is_ticket_subject_truncated_to_128_characters
    issue = IssueStruct.new(id: 42, subject: 'x' * 140)

    assert_equal "42: #{'x' * 124}", RedmineTgChat::Formatter.topic_title(issue)
  end

  def test_topic_title_uses_project_identifier_and_preserves_blank_subject_space
    issue = IssueStruct.new(id: 42, subject: "  \n\t", project: Struct.new(:identifier).new('demo'))
    assert_equal 'demo/42: ', RedmineTgChat::Formatter.topic_title(issue)

    issue.subject = '  Trimmed subject  '
    assert_equal 'demo/42: Trimmed subject', RedmineTgChat::Formatter.topic_title(issue)

    issue.subject = "line one\nline\ttwo"
    assert_equal "demo/42: line one line\ttwo", RedmineTgChat::Formatter.topic_title(issue)
  end

  def test_issue_message_escapes_html_and_includes_metadata_and_link
    issue = IssueStruct.new(
      id: 42,
      subject: '<subject>',
      author: Struct.new(:name).new('<Alice>'),
      project: Struct.new(:name).new('P<&>'),
      tracker: Struct.new(:name).new('Bug'),
      status: Struct.new(:name).new('New'),
      priority: Struct.new(:name).new('High'),
      assigned_to: Struct.new(:name).new('<Bob>'),
      description: '<script>alert(1)</script>'
    )

    Setting.stub(:protocol, 'https') do
      Setting.stub(:host_name, 'redmine.example') do
        message = RedmineTgChat::Formatter.issue_message(issue)

        assert_includes message, '&lt;subject&gt;'
        assert_includes message, '&lt;Alice&gt;'
        assert_includes message, '&lt;script&gt;'
        assert_includes message, 'https://redmine.example/issues/42'
        assert_includes message, 'Author:'
        assert_includes message, 'Project:'
      end
    end
  end

  def test_journal_message_formats_changes_notes_and_note_link
    issue = IssueStruct.new(id: 7)
    detail = Struct.new(:property, :prop_key, :old_value, :value).new('status', 'status', 'New', 'Closed')
    journal = Struct.new(:issue, :user, :details, :notes, :id).new(
      issue,
      Struct.new(:name).new('Alice'),
      [detail],
      '<updated>',
      9
    )

    Setting.stub(:protocol, 'https') do
      Setting.stub(:host_name, 'redmine.example') do
        message = RedmineTgChat::Formatter.journal_message(journal)

        assert_includes message, 'Alice'
        assert_includes message, 'New'
        assert_includes message, 'Closed'
        assert_includes message, '&lt;updated&gt;'
        assert_includes message, '#note-9'
      end
    end

    def test_journal_message_resolves_status_id_and_avoids_raw_column_name
      issue = IssueStruct.new(id: 7)
      detail = Struct.new(:property, :prop_key, :old_value, :value).new('attr', 'status_id', '1', '5')
      journal = Struct.new(:issue, :user, :details, :notes, :id).new(
        issue,
        Struct.new(:name).new('Alice'),
        [detail],
        '',
        9
      )

      message = RedmineTgChat::Formatter.journal_message(journal)

      assert_includes message, 'Status'
      assert_not_includes message, 'status_id:'
    end

    def test_long_comment_with_html_characters_is_truncated_before_escaping
      issue = IssueStruct.new(id: 7)
      detail = Struct.new(:property, :prop_key, :old_value, :value).new('attr', 'subject', '', '')
      journal = Struct.new(:issue, :user, :details, :notes, :id).new(
        issue,
        Struct.new(:name).new('Alice'),
        [detail],
        ('<&' * 2500),
        9
      )

      message = RedmineTgChat::Formatter.journal_message(journal)

      assert_operator message.length, :<=, 4096
      assert_not_includes message, '&lt;&lt;' # escaped content must remain bounded
    end
  end
end
