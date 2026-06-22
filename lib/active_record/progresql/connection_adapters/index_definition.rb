# frozen_string_literal: true

module ActiveRecord
  module ProgreSQL
    module ConnectionAdapters
      # Carries the ProgreSQL `global` flag on AR's IndexDefinition.
      #
      # AR's IndexDefinition has a fixed set of attributes and no slot for fork-specific
      # options, so the `global: true` DSL value would otherwise be dropped between the
      # migration call and DDL emission. This mixin adds the slot, so the flag survives
      # from `add_index(..., global: true)` through to the SchemaCreation visitor — and is
      # the same hook the schema dumper reads back when re-emitting `global: true`.
      module IndexDefinition
        attr_accessor :global

        def global?
          !!@global
        end
      end
    end
  end
end
