# frozen_string_literal: true

module ActiveRecord
  module ProgreSQL
    module ConnectionAdapters
      module PostgreSQL
        # Promotes a `global: true` primary key to a table-level GLOBAL constraint.
        #
        #   create_table :data, id: :uuid, global: true
        #     → "id" uuid DEFAULT gen_random_uuid() NOT NULL, PRIMARY KEY ("id") GLOBAL
        #
        # ProgreSQL only accepts the GLOBAL keyword on a table-level PRIMARY KEY/UNIQUE
        # constraint (grammar ConstraintElem) or on CREATE INDEX — never on an inline
        # column constraint. AR, however, emits a single-column PK inline on the column.
        # So we let AR build the column as usual (preserving its type, uuid default and
        # NOT NULL), then strip the inline PK and register a table-level PrimaryKeyDefinition
        # flagged global; SchemaCreation#visit_PrimaryKeyDefinition appends the keyword.
        #
        # `global:` is threaded here from `create_table` because SchemaStatements adds it to
        # #valid_primary_key_options. When omitted, behavior is unchanged (inline LOCAL PK).
        module TableDefinition
          def primary_key(name, type = :primary_key, **options)
            global = options.delete(:global)
            super(name, type, **options)
            return self unless global

            column = self[name]
            column.options.delete(:primary_key) if column
            primary_keys(Array(name.to_s)).global = true
            self
          end
        end
      end
    end
  end
end
