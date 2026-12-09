module RedmineTgChat
  module Patches
    module ProjectsHelperPatch
      extend ActiveSupport::Concern

      included do
        def project_settings_tabs
          tabs = super
          if @project.module_enabled?(:redmine_tg_chat) &&
             User.current.allowed_to?(:manage_redmine_tg_chat, @project)
            tabs << {
              name: 'redmine_tg_chat',
              action: :manage_redmine_tg_chat,
              partial: 'projects/settings/redmine_tg_chat',
              label: :label_redmine_tg_chat
            }
          end
          tabs
        end
      end
    end

  end
end
