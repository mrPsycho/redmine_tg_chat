require 'json'

require_relative 'redmine_tg_chat/configuration'
require_relative 'redmine_tg_chat/secret_store'
require_relative 'redmine_tg_chat/socks5_http'
require_relative 'redmine_tg_chat/proxy_rotator'
require_relative 'redmine_tg_chat/sync_context'
require_relative 'redmine_tg_chat/telegram_client'
require_relative 'redmine_tg_chat/chat_verifier'
require_relative 'redmine_tg_chat/formatter'
require_relative 'redmine_tg_chat/outbound_sync'
require_relative 'redmine_tg_chat/inbound_handler'
require_relative 'redmine_tg_chat/in_memory_proxy_scan_store'

module RedmineTgChat
  def self.apply_patches!
    require_relative 'redmine_tg_chat/patches/issue_patch'
    require_relative 'redmine_tg_chat/patches/journal_patch'
    require_relative 'redmine_tg_chat/patches/user_preference_patch'
    require_relative 'redmine_tg_chat/patches/projects_helper_patch'
    require_relative 'redmine_tg_chat/patches/setting_patch'
    require_relative 'redmine_tg_chat/hooks/view_hooks'

    Issue.include(Patches::IssuePatch) unless Issue.included_modules.include?(Patches::IssuePatch)
    Journal.include(Patches::JournalPatch) unless Journal.included_modules.include?(Patches::JournalPatch)
    UserPreference.include(Patches::UserPreferencePatch) unless UserPreference.included_modules.include?(Patches::UserPreferencePatch)
    ProjectsHelper.prepend(Patches::ProjectsHelperPatch) unless ProjectsHelper.ancestors.include?(Patches::ProjectsHelperPatch)
    Setting.include(Patches::SettingPatch) unless Setting.included_modules.include?(Patches::SettingPatch)

    Hooks::ViewHooks
  end
end
