# frozen_string_literal: true

require 'rails/railtie'

module ActiveRecord
  module ProgreSQL
    # Rails integration point. The adapter wiring is in the main require
    # (`active_record/progresql.rb`) via `ActiveSupport.on_load(:active_record)`, which fires
    # under Rails and plain ActiveRecord alike; the Railtie adds only the rake tasks.
    class Railtie < Rails::Railtie
      rake_tasks do
        load File.expand_path('tasks/progresql.rake', __dir__)
      end
    end
  end
end
