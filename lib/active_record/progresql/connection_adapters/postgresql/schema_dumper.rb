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
            if index.respond_to?(:global?) && index.global?
              parts << 'global: true' unless ActiveRecord::ProgreSQL::VanillaDump.enabled?
            end
            parts
          end

          # #22: VanillaDump mode — see lib/active_record/progresql/vanilla_dump.rb for the
          # translation itself. Only intercepts when both the mode is on AND the connection is
          # actually a ProgreSQL fork (a plain PostgreSQL connection has nothing to translate,
          # and `#progresql?`/`global?`/`primary_key_global?` may not even be defined on it).
          # Wraps `super` in a private buffer (same "call super into a fresh StringIO, then
          # post-process the string" idiom active_record-mti's own #table override uses)
          # so the transform sees the fully-composed create_table block — inherits:, columns,
          # and every other index already rendered — before it touches anything.
          def table(table_name, stream)
            unless ActiveRecord::ProgreSQL::VanillaDump.enabled? &&
                   @connection.respond_to?(:progresql?) && @connection.progresql?
              return super
            end

            buffer = StringIO.new
            super(table_name, buffer)
            stream.write(ActiveRecord::ProgreSQL::VanillaDump.transform(buffer.string, table_name, @connection))
            stream
          end
        end
      end
    end
  end
end
