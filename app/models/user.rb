class User < ApplicationRecord
  has_many :access_requests, foreign_key: :requester_id, inverse_of: :requester
  has_many :access_grants

  def approver?
    admin? || AppPass.config.approver_emails.include?(email.downcase)
  end

  def admin?
    AppPass.config.admin_emails.include?(email.downcase)
  end

  def self.record_membership!(member, authenticated: false)
    user = find_or_initialize_by(heroku_id: member.fetch(:heroku_id))
    user.assign_attributes(
      email: member.fetch(:email).downcase,
      name: member[:name].presence || member.fetch(:email),
      role: member.fetch(:role),
      last_team_verified_at: Time.current
    )
    user.last_authenticated_at = Time.current if authenticated
    user.save!
    user
  rescue ActiveRecord::RecordNotUnique
    retry if user&.new_record?
    raise
  end
end
