class Notification < ApplicationRecord
  belongs_to :recipient, class_name: "User", optional: true
  belongs_to :access_request, optional: true
  belongs_to :access_grant, optional: true
end
