class TeamApp < ApplicationRecord
  has_many :access_requests
  has_many :access_grants

  scope :available, -> { where(available: true) }

  def protected?
    self[:protected] || AppPass.config.protected?(heroku_id)
  end
end
