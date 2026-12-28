gem 'activesupport', '~> 7.2.0'
gem 'activerecord', '~> 7.2.0'
gem 'activejob', '~> 7.2.0'
gem 'minitest', '~> 5.25'

require 'active_support'
require 'active_support/core_ext'
require 'active_support/test_case'
require 'active_record'
require 'active_job'
require 'sqlite3'
require 'logger'
require 'tempfile'

require 'minitest/autorun'
require 'minitest/mock'

module MinitestKeywordMockCompatibility
  def expect(name, retval, args = [], **kwargs, &block)
    if kwargs.empty? && args.length == 1 && args.first.is_a?(Hash)
      kwargs = args.first
      args = []
    end
    super(name, retval, args, **kwargs, &block)
  end
end

Minitest::Mock.prepend(MinitestKeywordMockCompatibility)

ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
ActiveRecord::Schema.verbose = false

module Rails
  def self.application
    @application ||= Struct.new(:secret_key_base).new(
      'standalone-redmine-tg-chat-test-secret-key-at-least-32-bytes'
    ).then { |app| app }
  end

  def self.logger
    @logger ||= Logger.new($stdout).tap { |logger| logger.level = Logger::WARN }
  end
end

module Redmine
  module Hook
    class ViewListener
      def self.render_on(*)
      end
    end
  end
end

class Setting < ActiveRecord::Base
  self.table_name = 'settings'

  class << self
    attr_writer :plugin_redmine_tg_chat

    def plugin_redmine_tg_chat
      @plugin_redmine_tg_chat ||= {}
    end

    def protocol
      'https'
    end

    def host_name
      'redmine.example'
    end
  end
end

class User < ActiveRecord::Base
  STATUS_ACTIVE = 1

  def self.anonymous
    new(id: 0, login: 'anonymous', status: STATUS_ACTIVE)
  end
end

class Project < ActiveRecord::Base
  def module_enabled?(_name)
    TgChatProjectSubscription.where(project_id: id, enabled: true).exists?
  end
end

class Issue < ActiveRecord::Base
  belongs_to :project, optional: true
  has_many :journals, as: :journalized
  has_many :attachments, as: :container

  def closed?
    return true if closed_on.present?
    return false unless respond_to?(:status) && status

    status.respond_to?(:is_closed) ? status.is_closed : false
  end

  def current_journal
    journals.reorder(id: :desc).first rescue nil
  end

  def init_journal(user, notes)
    @current_journal = Journal.new(journalized_id: id, journalized_type: 'Issue', user_id: user&.id, notes: notes)
  end
end

class Journal < ActiveRecord::Base
  has_many :details, class_name: 'JournalDetail', dependent: :destroy

  belongs_to :issue, foreign_key: :journalized_id, optional: true
end

class JournalDetail < ActiveRecord::Base
  belongs_to :journal
end

class IssueStatus < ActiveRecord::Base
  def self.sorted
    [
      Struct.new(:id, :name).new(1, 'New'),
      Struct.new(:id, :name).new(2, 'Closed')
    ]
  end
end

class UserPreference < ActiveRecord::Base
end

class Attachment < ActiveRecord::Base
  def diskfile
    disk_filename.present? ? disk_filename : filename
  end

  def image?
    content_type.to_s.start_with?('image/')
  end
end

class ApplicationController
  def self.before_action(*)
  end
end

module ActionController
  class Parameters
  end
end

class ProjectsHelper
end

ActiveRecord::Schema.define do
  create_table :settings do |t|
    t.string :name
    t.text :value
  end

  create_table :users do |t|
    t.string :login
    t.string :firstname
    t.string :lastname
    t.string :mail
    t.string :language
    t.integer :status
  end

  create_table :projects do |t|
    t.string :name
    t.string :identifier
  end

  create_table :issue_statuses do |t|
    t.string :name
    t.boolean :is_closed, default: false, null: false
  end

  create_table :issues do |t|
    t.integer :project_id
    t.integer :status_id
    t.string :subject
    t.text :description
    t.datetime :closed_on
    t.datetime :updated_on
    t.datetime :created_on
  end

  create_table :journals do |t|
    t.integer :journalized_id
    t.string :journalized_type
    t.datetime :created_on
    t.text :notes
    t.integer :user_id
  end

  create_table :journal_details do |t|
    t.integer :journal_id
    t.string :property
    t.string :prop_key
    t.string :old_value
    t.string :value
  end

  create_table :user_preferences do |t|
    t.integer :user_id
  end

  create_table :attachments do |t|
    t.integer :container_id
    t.string :container_type
    t.string :filename
    t.integer :filesize
    t.string :content_type
    t.string :disk_filename
    t.datetime :created_on
  end
end

Dir[File.expand_path('../db/migrate/*.rb', __dir__)].sort.each do |migration_file|
  require migration_file
end

[
  CreateTgChatProjectSubscriptions,
  CreateTgChatIssueTopics,
  CreateTgChatUserMappings,
  CreateTgChatSyncedMessages,
  CreateTgChatProxyEntries,
  CreateTgChatProxyScans,
  ResetConversationModeToExplicitMarks,
  AddUniquenessGuardsForTgChatSync,
  AddSyncKeyToTgChatSyncedMessages,
  AddClosureFieldsToTgChatIssueTopics,
  FixSyncedMessageIndexesForJournalAttachments
].each do |migration|
  migration.new.migrate(:up)
end

root = File.expand_path('..', __dir__)
$LOAD_PATH.unshift File.join(root, 'lib')
$LOAD_PATH.unshift root

require 'redmine_tg_chat'

ActiveJob::Base.queue_adapter = :test

Dir[File.join(root, 'app/models/*.rb')].sort.each { |file| require file }
Dir[File.join(root, 'app/jobs/*.rb')].sort.each { |file| require file }

RedmineTgChat.apply_patches!
