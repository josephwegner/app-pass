class CreateAppPass < ActiveRecord::Migration[8.1]
  def change
    create_table :users do |t|
      t.string :heroku_id, null: false
      t.string :email, null: false
      t.string :name, null: false
      t.string :role, null: false
      t.datetime :last_authenticated_at
      t.datetime :last_team_verified_at
      t.timestamps
      t.index :heroku_id, unique: true
    end

    create_table :team_apps do |t|
      t.string :heroku_id, null: false
      t.string :name, null: false
      t.string :region
      t.string :space
      t.boolean :available, default: true, null: false
      t.boolean :protected, default: false, null: false
      t.datetime :last_synced_at, null: false
      t.timestamps
      t.index :heroku_id, unique: true
    end

    create_table :access_requests do |t|
      t.references :requester, null: false, foreign_key: { to_table: :users }
      t.references :team_app, null: false, foreign_key: true
      t.references :approver, foreign_key: { to_table: :users }
      t.bigint :parent_grant_id
      t.string :kind, null: false
      t.text :requested_permissions, array: true, null: false
      t.integer :requested_duration_seconds, null: false
      t.integer :approved_duration_seconds
      t.text :reason, null: false
      t.string :reference
      t.string :status, null: false, default: "pending"
      t.text :decision_reason
      t.datetime :decided_at
      t.timestamps
      t.index %i[requester_id team_app_id], unique: true, name: "one_pending_access_per_user_app",
        where: "status = 'pending' AND kind = 'access'"
      t.index :parent_grant_id, unique: true, name: "one_pending_extension_per_grant",
        where: "status = 'pending' AND kind = 'extension'"
      t.index %i[status created_at]
      t.check_constraint "kind IN ('access', 'extension')", name: "access_request_kind"
      t.check_constraint "(kind = 'extension') = (parent_grant_id IS NOT NULL)", name: "access_request_parent"
      t.check_constraint "status IN ('pending', 'approved', 'denied', 'cancelled', 'activation_failed', 'fulfilled')",
        name: "access_request_status"
      t.check_constraint "cardinality(requested_permissions) BETWEEN 1 AND 3 AND " \
        "requested_permissions <@ ARRAY['deploy', 'operate', 'manage']::text[]", name: "access_request_permissions"
      t.check_constraint "requested_duration_seconds > 0 AND " \
        "(approved_duration_seconds IS NULL OR approved_duration_seconds BETWEEN 1 AND requested_duration_seconds)",
        name: "access_request_duration"
    end

    create_table :access_grants do |t|
      t.references :access_request, null: false, foreign_key: true, index: { unique: true }
      t.references :user, null: false, foreign_key: true
      t.references :team_app, null: false, foreign_key: true
      t.text :baseline_permissions, array: true, null: false, default: []
      t.text :permissions_added, array: true, null: false, default: []
      t.text :verified_permissions, array: true, null: false, default: []
      t.string :status, null: false
      t.datetime :starts_at
      t.datetime :expires_at
      t.datetime :revoked_at
      t.datetime :warning_at
      t.datetime :warned_at
      t.datetime :activation_attempted_at
      t.datetime :retry_at
      t.string :revocation_kind
      t.integer :revocation_attempts, null: false, default: 0
      t.string :last_error
      t.timestamps
      t.index %i[user_id team_app_id], unique: true, name: "one_open_grant_per_user_app",
        where: "status IN ('activating', 'active', 'revoking', 'revocation_failed')"
      t.index %i[status expires_at]
      t.index %i[status retry_at]
      t.index %i[status warning_at]
      t.check_constraint "status IN ('activating', 'active', 'revoking', 'expired', 'revoked', " \
        "'revocation_failed', 'activation_failed', 'no_change', 'app_deleted')", name: "access_grant_status"
      t.check_constraint "permissions_added <@ ARRAY['deploy', 'operate', 'manage']::text[]", name: "grant_delta"
    end
    add_foreign_key :access_requests, :access_grants, column: :parent_grant_id

    create_table :audit_events do |t|
      t.references :actor, foreign_key: { to_table: :users }
      t.references :access_request, foreign_key: true
      t.references :access_grant, foreign_key: true
      t.references :team_app, foreign_key: true
      t.string :event_type, null: false
      t.jsonb :data, null: false, default: {}
      t.string :correlation_id, null: false
      t.datetime :created_at, null: false
      t.index :created_at
      t.index :correlation_id
    end
    reversible do |dir|
      dir.up do
        execute <<~SQL
          CREATE FUNCTION app_pass_immutable_audit_event() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN
            RAISE EXCEPTION 'AppPass audit events are append-only';
          END;
          $$;
          CREATE TRIGGER app_pass_immutable_audit_event
            BEFORE UPDATE OR DELETE OR TRUNCATE ON audit_events
            FOR EACH STATEMENT EXECUTE FUNCTION app_pass_immutable_audit_event();
        SQL
      end
      dir.down { execute "DROP FUNCTION app_pass_immutable_audit_event() CASCADE" }
    end

    create_table :notifications do |t|
      t.string :audience, null: false
      t.references :recipient, foreign_key: { to_table: :users }
      t.references :access_request, foreign_key: true
      t.references :access_grant, foreign_key: true
      t.string :event_type, null: false
      t.text :text, null: false
      t.datetime :delivered_at
      t.datetime :next_attempt_at
      t.integer :attempts, null: false, default: 0
      t.string :last_error
      t.timestamps
      t.index :next_attempt_at, where: "delivered_at IS NULL"
    end

    create_table :system_settings do |t|
      t.string :key, null: false
      t.jsonb :value
      t.timestamps
      t.index :key, unique: true
    end
  end
end
