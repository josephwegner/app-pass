class AccessRequest < ApplicationRecord
  belongs_to :requester, class_name: "User", inverse_of: :access_requests
  belongs_to :team_app
  belongs_to :approver, class_name: "User", optional: true
  belongs_to :parent_grant, class_name: "AccessGrant", optional: true
  has_one :access_grant
  has_many :audit_events

  scope :pending, -> { where(status: "pending") }

  def pending? = status == "pending"
  def extension? = kind == "extension"
end
