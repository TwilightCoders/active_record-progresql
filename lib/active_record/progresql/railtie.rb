# frozen_string_literal: true

require 'rails/railtie'

module ActiveRecord
  module ProgreSQL
    # Rails integration point. The actual adapter wiring is centralized in the main
    # require (`active_record/progresql.rb`) via `ActiveSupport.on_load(:active_record)`,
    # which fires under Rails and plain ActiveRecord alike — so there's nothing Rails-
    # specific to do here yet. This Railtie exists as the seam for future Rails-only
    # integration (generators, rake tasks, configuration).
    class Railtie < Rails::Railtie
    end
  end
end
