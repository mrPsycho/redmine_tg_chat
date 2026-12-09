class TgChatProxyEntry < ActiveRecord::Base
  VALID_STATUSES = %w[active unchecked failed].freeze

  validates :proxy_url, presence: true, uniqueness: true
  validates :status, inclusion: { in: VALID_STATUSES }

  scope :active_entries, -> { where(status: 'active') }
  scope :unchecked_entries, -> { where(status: 'unchecked') }
  scope :failed_entries, -> { where(status: 'failed') }
  scope :ordered_candidates, -> { order(position: :asc, id: :asc) }

  def self.active_entry
    active_entries.order(updated_at: :desc, id: :desc).first
  end

  def self.stats
    {
      total: count,
      active: active_entries.count,
      unchecked: unchecked_entries.count,
      failed: failed_entries.count
    }
  end
end
