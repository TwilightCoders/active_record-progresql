# frozen_string_literal: true

module ActiveRecord
  module ProgreSQL
    module ConnectionAdapters
      module PostgreSQL
        # Detects, over an ordinary SQL connection, whether the connected server is the
        # ProgreSQL fork (which supports GLOBAL spanning indexes / cross-child FKs) rather
        # than vanilla PostgreSQL. `version()` is unreliable — the fork reports a plain
        # "PostgreSQL <n>" string — so we probe for fork-only catalog objects instead.
        #
        # Forward-compatible by design (per the ProgreSQL maintainer): prefer the *blessed*
        # `progresql_version()` SQL function when present, and fall back to the
        # `pg_index_partition` bootstrap system catalog (created by initdb in every fork
        # cluster, foundational to the spanning mechanism) so detection also works on fork
        # builds that predate the function. Both checks are catalog lookups — no GLOBAL
        # objects need exist yet. Results are memoized per connection.
        module Detection
          PROBE_SQL = <<~SQL
            SELECT coalesce(to_regproc('progresql_version') IS NOT NULL, false)
                OR (to_regclass('pg_catalog.pg_index_partition') IS NOT NULL) AS is_progresql
          SQL

          VERSION_FN_SQL = "SELECT to_regproc('progresql_version') IS NOT NULL"

          # True on the ProgreSQL fork, false on vanilla PostgreSQL (or if the probe fails).
          def progresql?
            return @progresql unless @progresql.nil?

            @progresql = type_cast_progresql_flag(query_value(PROBE_SQL))
          rescue StandardError
            @progresql = false
          end

          # The fork's feature-set version string from `progresql_version()`, or nil on
          # vanilla PostgreSQL / fork builds predating the function. Gate version-specific
          # behavior on this.
          def progresql_version
            return @progresql_version if defined?(@progresql_version)

            @progresql_version =
              if type_cast_progresql_flag(query_value(VERSION_FN_SQL))
                query_value('SELECT progresql_version()')
              end
          rescue StandardError
            @progresql_version = nil
          end

          private

          def type_cast_progresql_flag(value)
            ActiveModel::Type::Boolean.new.cast(value) == true
          end
        end
      end
    end
  end
end
