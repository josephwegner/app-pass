module AppPass
  class PlatformError < StandardError
    MESSAGES = {
      unauthorized: "Heroku did not authorize the operation.",
      unsafe_target: "The app or collaborator could not be verified for this operation.",
      app_deleted: "Heroku no longer has this app.",
      not_found: "Heroku did not find the requested resource.",
      conflict: "The Heroku record changed during this operation.",
      rate_limited: "Heroku is temporarily rate limiting requests.",
      unavailable: "The Heroku Platform API is temporarily unavailable.",
      invalid_response: "The Heroku Platform API returned an unexpected response."
    }.freeze
    AMBIGUOUS_OUTCOMES = %i[unavailable invalid_response].freeze

    attr_reader :category, :retry_after

    def initialize(category, retry_after: nil, mutation_possible: AMBIGUOUS_OUTCOMES.include?(category))
      @category = category
      @retry_after = retry_after
      @mutation_possible = mutation_possible
      super(MESSAGES.fetch(category))
    end

    def mutation_possible?
      @mutation_possible
    end
  end
end
