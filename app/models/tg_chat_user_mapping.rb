class TgChatUserMapping < ActiveRecord::Base
  belongs_to :user

  validates :user_id, presence: true, uniqueness: true
  validates :telegram_username, presence: true, uniqueness: true

  before_validation :normalize_telegram_username

  def self.normalize_username(raw)
    raw.to_s.strip.delete_prefix('@').strip.downcase
  end

  def self.sync_for_user(user, raw_username)
    normalized = normalize_username(raw_username)

    if normalized.blank?
      find_by(user_id: user.id)&.destroy
      return nil
    end

    mapping = find_or_initialize_by(user_id: user.id)
    mapping.telegram_username = normalized
    mapping.save!
    mapping
  end

  def self.find_user_by_telegram_username(raw)
    normalized = normalize_username(raw)
    return nil if normalized.blank?

    joins(:user).find_by(telegram_username: normalized)&.user
  end

  private

  def normalize_telegram_username
    self.telegram_username = self.class.normalize_username(telegram_username)
  end
end
