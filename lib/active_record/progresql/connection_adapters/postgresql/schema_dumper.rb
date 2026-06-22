# frozen_string_literal: true

module ActiveRecord
  module ProgreSQL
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
        # Re-emits `global: true` on dumped index and primary-key lines, so a spanning
        # ProgreSQL schema survives `db:schema:dump` and `schema.rb` stays canonical (no
        # forced fallback to structure.sql).
        #
        # The introspection side (recovering the flag) lives in SchemaStatements#indexes and
        # #table_options; this module is purely the dumper-output side. Prepended onto
        # ActiveRecord::SchemaDumper (where #index_parts lives).
        module SchemaDumper
          # `t.index` (indexes_in_create) and `add_index` (indexes) both render through here.
          def index_parts(index)
            parts = super
            parts << 'global: true' if index.respond_to?(:global?) && index.global?
            parts
          end
        end
      end
    end
  end
end
