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
      add_chat_verification_flash(subscription) if enabled
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotDestroyed => e
    flash[:error] = l(:error_redmine_tg_chat_project_settings_saved, message: e.message)
  ensure
    redirect_to settings_project_path(@project, tab: 'redmine_tg_chat')
  end

  def verify
    subscription = TgChatProjectSubscription.for_project(@project)
    chat_id = params[:chat_id].to_s.strip
    chat_id = subscription.chat_id.to_s if chat_id.blank?

    if chat_id.blank?
      flash[:warning] = l(:warning_redmine_tg_chat_chat_id_missing)
    else
      add_chat_verification_flash(
        subscription || TgChatProjectSubscription.new(project: @project, chat_id: chat_id),
        chat_id: chat_id
      )
    end
  ensure
    redirect_to settings_project_path(@project, tab: 'redmine_tg_chat')
  end

  private

  def add_chat_verification_flash(subscription, chat_id: nil)
    chat_id ||= subscription.chat_id
    result = RedmineTgChat::ChatVerifier.new.verify(
      chat_id: chat_id,
      auto_create_topics: subscription.auto_create_topics?
    )

    if result[:ok]
      flash[:notice] = [
        l(:notice_redmine_tg_chat_project_settings_saved),
        l(:notice_redmine_tg_chat_chat_verified,
          title: result[:chat_title], username: result[:bot_username])
      ].join(' ')
    elsif result[:warnings].present?
      flash[:warning] = result[:warnings].join(' ')
    end
  rescue StandardError => e
    flash[:warning] = l(:warning_redmine_tg_chat_check_failed,
                        message: RedmineTgChat::TelegramClient.safe_error_message(e))
  end
end
