require 'cgi'

module RedmineTgChat
  module Formatter
    module_function

    def topic_title(issue)
      subject = issue.subject.to_s.gsub(/[\r\n]+/, ' ').strip
      project_identifier = begin
        issue.project&.identifier.to_s.strip
      rescue StandardError
        ''
      end
      title = if project_identifier.present?
                "#{project_identifier}/#{issue.id}: #{subject}"
              else
                "#{issue.id}: #{subject}"
              end
      title.slice(0, 128)
    end

    def issue_url(issue)
      protocol = Setting.protocol.to_s.presence || 'http'
      host = Setting.host_name.to_s
      "#{protocol}://#{host}/issues/#{issue.id}"
    end

    def issue_message(issue)
      private_badge = issue.respond_to?(:is_private?) && issue.is_private? ? '🔒 <b>Private issue</b> ' : ''
      title = escape(issue.subject.to_s.strip)
      author = escape(issue.author&.name)
      project = escape(issue.project&.name)
      tracker = escape(issue.tracker&.name)
      status = escape(issue.status&.name)
      priority = escape(issue.priority&.name)
      assignee = escape(issue.assigned_to&.name)
      link = escape(issue_url(issue))

      lines = ["#{private_badge}<b><a href=\"#{link}\">##{issue.id}: #{title}</a></b>"]
      lines << "Author: #{author}" if author.present?
      lines << "Project: #{project}" if project.present?
      lines << "Tracker: #{tracker}" if tracker.present?
      lines << "Status: #{status}" if status.present?
      lines << "Priority: #{priority}" if priority.present?
      lines << "Assignee: #{assignee}" if assignee.present?
      lines << ''
      lines << escape(issue.description.to_s.strip) if issue.description.present?
      truncate_html(lines.join("\n"), 4096)
    end

    def journal_message(journal)
      issue = journal.issue
      author = escape(journal.user&.name || 'Unknown')
      badge = journal.respond_to?(:private_notes?) && journal.private_notes? ? '🔒 <b>Private note</b> ' : ''
      lines = ["#{badge}<b>#{author}</b>"]

      changes = journal.details.reject { |detail| detail.property == 'attachment' }.map do |detail|
        old_value = detail.old_value.to_s
        new_value = detail.value.to_s
        property_name = journal_detail_name(detail)
        old_value = journal_detail_value(detail, old_value)
        new_value = journal_detail_value(detail, new_value)
        property = escape(property_name)
        if old_value.present? && new_value.present?
          "#{property}: #{escape(old_value)} -> #{escape(new_value)}"
        elsif new_value.present?
          "#{property}: #{escape(new_value)}"
        elsif old_value.present?
          "#{property}: removed #{escape(old_value)}"
        else
          property
        end
      end
      lines.concat(changes.map { |change| "Change: #{change}" })

      note = journal.notes.to_s.strip
      lines << escape(note) if note.present?
      lines << ''
      lines << "<a href=\"#{escape(issue_url(issue))}#note-#{journal.id}\">#note-#{journal.id}</a>"
      truncate_html(lines.join("\n"), 4096)
    end

    def journal_detail_name(detail)
      key = detail.prop_key.to_s
      names = {
        'status_id' => 'Status',
        'assigned_to_id' => 'Assignee',
        'priority_id' => 'Priority',
        'tracker_id' => 'Tracker',
        'category_id' => 'Category',
        'fixed_version_id' => 'Target version',
        'subject' => 'Subject',
        'project_id' => 'Project',
        'done_ratio' => 'Done',
        'estimated_hours' => 'Estimated time',
        'spent_hours' => 'Spent time',
        'start_date' => 'Start date',
        'due_date' => 'Due date'
      }
      names[key] || names[detail.property.to_s] ||
        key.presence || detail.property.to_s.presence || 'Change'
    end

    def journal_detail_value(detail, value)
      return '' if value.blank?
      key = detail.prop_key.to_s
      klass = {
        'status_id' => IssueStatus,
        'assigned_to_id' => Principal,
        'priority_id' => IssuePriority,
        'tracker_id' => Tracker,
        'category_id' => IssueCategory,
        'fixed_version_id' => Version,
        'project_id' => Project
      }[key]
      return "#{value}%" if key == 'done_ratio'
      return value unless klass
      klass.find_by(id: value.to_i)&.name.to_s.presence || value
    rescue StandardError
      value
    end

    def escape(value)
      CGI.escapeHTML(value.to_s)
    end

    def truncate_html(text, limit)
      text = text.to_s
      text.length > limit ? "#{text.slice(0, [limit - 1, 0].max)}…" : text
    end
  end
end
