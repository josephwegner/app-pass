class AuditEvent < ApplicationRecord
  belongs_to :actor, class_name: "User", optional: true
  belongs_to :access_request, optional: true
  belongs_to :access_grant, optional: true
  belongs_to :team_app, optional: true

  def readonly? = persisted?
end
