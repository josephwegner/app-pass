class CreateDemoCollaborators < ActiveRecord::Migration[8.1]
  def change
    create_table :demo_collaborators do |table|
      table.string :heroku_app_id, null: false
      table.string :heroku_user_id, null: false
      table.string :permissions, array: true, null: false, default: []
      table.index %i[heroku_app_id heroku_user_id], unique: true
    end
  end
end
