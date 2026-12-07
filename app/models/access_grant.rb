class AccessGrant < ApplicationRecord
  OPEN_STATUSES = %w[activating active revoking revocation_failed].freeze

  belongs_to :access_request
  belongs_to :user
  belongs_to :team_app
  has_many :extensions, class_name: "AccessRequest", foreign_key: :parent_grant_id, inverse_of: :parent_grant
  has_many :audit_events

  scope :open, -> { where(status: OPEN_STATUSES) }

  def active? = status == "active"
end
