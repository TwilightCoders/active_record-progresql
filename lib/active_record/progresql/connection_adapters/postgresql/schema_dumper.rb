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

          # A GLOBAL unique constraint keeps `global: true` (dropped in a vanilla dump).
          # Mirrors ActiveRecord 8.1's PostgreSQL #unique_constraints_in_create; re-sync on AR
          # upgrades. Prepended onto the PostgreSQL dumper, which defines it.
          module UniqueConstraints
            private

            def unique_constraints_in_create(table, stream)
              unique_constraints = @connection.unique_constraints(table)
              return if unique_constraints.empty?

              statements = unique_constraints.map do |uc|
                parts = [uc.column.inspect]
                parts << "nulls_not_distinct: #{uc.nulls_not_distinct.inspect}" if uc.nulls_not_distinct
                parts << "deferrable: #{uc.deferrable.inspect}" if uc.deferrable
                parts << "name: #{uc.name.inspect}" if uc.export_name_on_schema_dump?
                parts << 'global: true' if uc.options[:global] && !ActiveRecord::ProgreSQL::VanillaDump.enabled?
                "    t.unique_constraint #{parts.join(', ')}"
              end
              stream.puts statements.sort.join("\n")
            end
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
