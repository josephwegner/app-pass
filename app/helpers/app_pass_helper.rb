module AppPassHelper
  PERMISSIONS = {
    "deploy" => {
      icon: "deploy-28",
      summary: "Push code and manage releases.",
      details: "Push code and create releases, view or edit config vars, create and manage free add-ons, attach add-ons, run one-off commands, roll back releases, scale and resize processes, and change maintenance mode."
    },
    "operate" => {
      icon: "console-28",
      summary: "Investigate and operate a running app.",
      details: "View logs, view or edit config vars, restart, scale and resize processes, run one-off commands, roll back releases, migrate stacks, manage logging drains and alerts, and provision or change paid add-ons."
    },
    "manage" => {
      icon: "lock-locked-28",
      summary: "Administer the app and its access.",
      details: "Change other users’ app permissions, add or remove collaborators, rename, delete, transfer, lock or unlock the app, and manage domains and certificates."
    }
  }.freeze

  MANAGE_WARNING = "Manage access can change other users’ permissions and perform destructive actions, including deleting or transferring this app. Automatic expiration removes the permission later, but it cannot undo actions performed while access is active."

  STATUS_NAMES = {
    "pending" => "Pending approval",
    "active" => "Access active",
    "no_request" => "No request",
    "activating" => "Activating",
    "activation_failed" => "Activation failed",
    "revoking" => "Revocation in progress",
    "revocation_failed" => "Revocation failed",
    "app_deleted" => "App deleted"
  }.freeze

  STATUS_STYLES = {
    "pending" => "waiting",
    "approved" => "good",
    "active" => "good",
    "fulfilled" => "good",
    "healthy" => "good",
    "available" => "good",
    "degraded" => "waiting",
    "unauthorized" => "danger",
    "unsafe_target" => "danger",
    "protected" => "protected",
    "activating" => "waiting",
    "revoking" => "waiting",
    "activation_failed" => "danger",
    "revocation_failed" => "danger",
    "denied" => "danger"
  }.freeze

  def icon(name, size: 16, label: nil)
    title_id = "icon-#{SecureRandom.hex(6)}" if label
    attributes = label ? { role: "img", aria: { labelledby: title_id } } : { aria: { hidden: true } }
    tag.svg(class: "ap-icon dib v-mid", width: size, height: size, focusable: "false", **attributes) do
      tag.title(label.to_s, id: title_id) + tag.use(href: "/app-pass/malibu.svg##{name}")
    end
  end

  def status_label(status)
    STATUS_NAMES.fetch(status.to_s) { status.to_s.humanize }
  end

  def status_badge(status, label: nil)
    style = STATUS_STYLES.fetch(status.to_s, "neutral")
    tag.span(class: "ap-badge ap-badge--#{style}") do
      tag.span(class: "ap-dot", aria: { hidden: true }) + (label || status_label(status))
    end
  end

  def permission_badges(permissions)
    safe_join(Array(permissions).map { |permission| tag.span(permission.to_s.capitalize, class: "ap-permission") }, " ")
  end

  def duration_label(seconds)
    seconds = seconds.to_i
    hours, remainder = seconds.divmod(3600)
    minutes, seconds = remainder.divmod(60)
    parts = [[hours, "hour"], [minutes, "minute"], [seconds, "second"]]
    labels = parts.filter_map { |value, unit| pluralize(value, unit) if value.positive? }
    labels.presence&.to_sentence || "0 seconds"
  end

  def absolute_time(timestamp)
    return "—" unless timestamp
    timestamp = Time.iso8601(timestamp) if timestamp.is_a?(String)
    tag.time(timestamp.strftime("%b %-d, %Y, %-I:%M %p %Z"), datetime: timestamp.iso8601, data: { local_time: true })
  rescue ArgumentError
    "—"
  end

  def countdown(timestamp)
    return unless timestamp
    remaining = (timestamp - Time.current).ceil
    text = remaining.positive? ? "Expires in #{duration_label(remaining)}" : "Deadline passed"
    tag.span(text, class: "ap-countdown", data: { expires: timestamp.iso8601 })
  end

  def deadline_open?(grant)
    grant.status == "active" && grant.expires_at && grant.expires_at.future?
  end

  def dashboard_url(app)
    "https://dashboard.heroku.com/apps/#{ERB::Util.url_encode(app.name)}"
  end

  def navigation_link(label, path, active:)
    link_to label, path, class: "ap-nav-link#{' is-current' if active}", aria: { current: active ? "page" : nil }
  end

  def action_link(label, path, icon_name = nil, style: "secondary", **attributes)
    link_to path, class: "ap-button ap-button--#{style} hk-link", **attributes do
      safe_join([icon_name && icon(icon_name), label].compact, " ")
    end
  end

  def action_button(label, icon_name = nil, style: "secondary", **attributes)
    button_tag type: "submit", class: "ap-button ap-button--#{style}", **attributes do
      safe_join([icon_name && icon(icon_name), label].compact, " ")
    end
  end

  def audit_value(value)
    case value
    when Array then value.map { |item| audit_value(item) }.join(", ")
    when Hash then value.map { |key, item| "#{key.to_s.humanize} #{audit_value(item)}" }.join(" · ")
    when nil then "—"
    else value.to_s
    end
  end
end
