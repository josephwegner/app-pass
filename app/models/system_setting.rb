class SystemSetting < ApplicationRecord
  def self.read(key, default = nil)
    value = find_by(key:)&.value
    value.nil? ? default : value
  end

  def self.write!(key, value)
    upsert({ key:, value: }, unique_by: :key)
    value
  end
end
