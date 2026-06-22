# frozen_string_literal: true

module ActiveRecord
  module ProgreSQL
    module ConnectionAdapters
      # Carries the ProgreSQL `global` flag on AR's PrimaryKeyDefinition.
      #
      # A GLOBAL primary key must be emitted as a *table-level* constraint
      # (`PRIMARY KEY (id) GLOBAL`) — the fork grammar accepts GLOBAL on ConstraintElem
      # and IndexStmt, but not on an inline column constraint. So TableDefinition#primary_key
      # promotes the column's inline PK to a table-level PrimaryKeyDefinition and sets this
      # flag, which the SchemaCreation visitor reads to append the keyword.
      module PrimaryKeyDefinition
        attr_accessor :global

        def global?
          !!@global
        end
      end
    end
  end
end
