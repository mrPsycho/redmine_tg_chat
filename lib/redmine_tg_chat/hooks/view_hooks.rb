module RedmineTgChat
  module Hooks
    class ViewHooks < Redmine::Hook::ViewListener
      render_on :view_my_account_preferences,
                partial: 'hooks/redmine_tg_chat/user_preferences'
      render_on :view_users_form_preferences,
                partial: 'hooks/redmine_tg_chat/user_preferences'
    end
  end
end
