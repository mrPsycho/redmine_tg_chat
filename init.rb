Redmine::Plugin.register :redmine_tg_chat do
  name 'Redmine TG Chat'
  author 'mrpsycho'
  description 'Telegram chat integration for Redmine issues'
  version '0.1.0'
  url 'https://github.com/mrpsycho/redmine_tg_chat'
  requires_redmine version_or_higher: '5.0.0'

  settings default: {
    'bot_token_encrypted' => '',
    'webhook_secret_encrypted' => '',
    'bot_username' => '',
    'fallback_user_id' => '',
    'webhook_url' => '',
    'default_conversation_active' => '0'
  }, partial: 'settings/redmine_tg_chat'

  project_module :redmine_tg_chat do
    permission :manage_redmine_tg_chat,
               { tg_chat_project_settings: [:update] },
               require: :loggedin
  end
end

require_relative 'lib/redmine_tg_chat.rb'

prepare = if defined?(ActiveSupport::Reloader)
            ActiveSupport::Reloader.method(:to_prepare)
          else
            Rails.configuration.method(:to_prepare)
          end

prepare.call do
  issue_patch = RedmineTgChat::Patches::IssuePatch
  journal_patch = RedmineTgChat::Patches::JournalPatch
  preference_patch = RedmineTgChat::Patches::UserPreferencePatch
  helper_patch = RedmineTgChat::Patches::ProjectsHelperPatch
  setting_patch = RedmineTgChat::Patches::SettingPatch

  Issue.include(issue_patch) unless Issue.included_modules.include?(issue_patch)
  Journal.include(journal_patch) unless Journal.included_modules.include?(journal_patch)
  UserPreference.include(preference_patch) unless UserPreference.included_modules.include?(preference_patch)
  ProjectsHelper.include(helper_patch) unless ProjectsHelper.included_modules.include?(helper_patch)
  Setting.include(setting_patch) unless Setting.included_modules.include?(setting_patch)

  RedmineTgChat::Hooks::ViewHooks
end
