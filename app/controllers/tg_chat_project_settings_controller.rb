class TgChatProjectSettingsController < ApplicationController
  before_action :find_project_by_project_id
  before_action :authorize

  def update
    attributes = params.require(:subscription).permit(
      :chat_id, :enabled, :auto_create_topics, :replicate_journals
    )

    chat_id = attributes[:chat_id].to_s.strip
    enabled = ActiveModel::Type::Boolean.new.cast(attributes[:enabled])
    auto_create_topics = ActiveModel::Type::Boolean.new.cast(attributes[:auto_create_topics])
    replicate_journals = ActiveModel::Type::Boolean.new.cast(attributes[:replicate_journals])

    subscription = TgChatProjectSubscription.for_project(@project)

    if chat_id.blank? && !enabled
      subscription&.destroy
      flash[:notice] = l(:notice_redmine_tg_chat_project_settings_saved)
    else
      subscription ||= TgChatProjectSubscription.new(project: @project)
      subscription.assign_attributes(
        chat_id: chat_id,
        enabled: enabled,
        auto_create_topics: auto_create_topics,
        replicate_journals: replicate_journals
      )
      subscription.save!
      flash[:notice] = l(:notice_redmine_tg_chat_project_settings_saved)
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotDestroyed => e
    flash[:error] = l(:error_redmine_tg_chat_project_settings_saved, message: e.message)
  ensure
    redirect_to settings_project_path(@project, tab: 'redmine_tg_chat')
  end
end
