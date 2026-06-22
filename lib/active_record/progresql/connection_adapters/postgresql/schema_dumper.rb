# frozen_string_literal: true

module ActiveRecord
  module Progresql
    module ConnectionAdapters
      module PostgreSQL
        # Extends ActiveRecord's schema dumper so GLOBAL / spanning / cross-child-FK
        # features survive `db:schema:dump`. This round-trip is the load-bearing reason
        # schema.rb (not structure.sql) can stay canonical for a ProgreSQL database:
        # without it, a standard dump silently drops the GLOBAL keyword (unknown to vanilla
        # AR) → a lossy schema.rb → forced fallback to schema_format = :sql.
        #
        # Target: introspect spanning indexes from ProgreSQL's catalogs / pg_index flags
        # and emit `global: true` on the corresponding index / primary-key lines, so a
        # dump → load cycle reproduces the exact spanning placement.
        module SchemaDumper
          # TODO(agent): detect spanning (GLOBAL) indexes during introspection.
          # TODO(agent): emit `global: true` on the dumped index/primary_key lines.
          # TODO(agent): round-trip test — build from db/structure.sql, dump, reload,
          #   assert the spanning indexes survive identically.
        end
      end
    end
  end
end
