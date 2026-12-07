class HealthController < ApplicationController
  def show
    ApplicationRecord.with_connection { |connection| connection.select_value("SELECT 1") }
    render plain: "ok"
  rescue ActiveRecord::ActiveRecordError
    render plain: "unavailable", status: :service_unavailable
  end
end
