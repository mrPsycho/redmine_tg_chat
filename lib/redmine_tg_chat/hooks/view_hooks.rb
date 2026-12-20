module RedmineTgChat
  module Hooks
    class ViewHooks < Redmine::Hook::ViewListener
      render_on :view_my_account_preferences,
                partial: 'hooks/redmine_tg_chat/user_preferences'
      render_on :view_users_form_preferences,
                partial: 'hooks/redmine_tg_chat/user_preferences'
      render_on :view_issues_show_details_bottom,
                partial: 'hooks/redmine_tg_chat/issue_topic_link'
    end
  end
end
