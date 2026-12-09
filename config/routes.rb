post 'redmine_tg_chat/webhook',
     to: 'tg_chat_webhooks#receive',
     as: :redmine_tg_chat_webhook

post 'redmine_tg_chat/admin/test_connection',
     to: 'tg_chat_admin#test_connection',
     as: :redmine_tg_chat_test_connection
post 'redmine_tg_chat/admin/set_webhook',
     to: 'tg_chat_admin#set_webhook',
     as: :redmine_tg_chat_set_webhook
post 'redmine_tg_chat/admin/delete_webhook',
     to: 'tg_chat_admin#delete_webhook',
     as: :redmine_tg_chat_delete_webhook
post 'redmine_tg_chat/admin/ensure_bot_user',
     to: 'tg_chat_admin#ensure_bot_user',
     as: :redmine_tg_chat_ensure_bot_user

patch 'projects/:project_id/tg_chat_settings',
      to: 'tg_chat_project_settings#update',
      as: :project_tg_chat_settings
put 'projects/:project_id/tg_chat_settings',
    to: 'tg_chat_project_settings#update'
