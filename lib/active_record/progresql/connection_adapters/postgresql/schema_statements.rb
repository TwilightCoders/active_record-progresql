# frozen_string_literal: true

module ActiveRecord
  module ProgreSQL
    module ConnectionAdapters
      module PostgreSQL
        # Extends ActiveRecord's PostgreSQL SchemaStatements to express ProgreSQL GLOBAL
        # spanning indexes in the DDL that migrations generate.
        #
        # DSL surface (target):
        #
        #   create_table :data, id: :uuid, primary_key: { global: true }   # PRIMARY KEY (id) GLOBAL
        #   add_index :entity, :id, unique: true, global: true             # CREATE UNIQUE INDEX ... GLOBAL
        #   t.index :id, unique: true, global: true
        #
        # `global: true` appends the GLOBAL keyword to the generated index DDL. Omitted
        # (the default) → a normal LOCAL index, unchanged behavior.
        #
        # This module handles the index path (`add_index` / `t.index`). It lifts `global:`
        # out of the index options so AR's `assert_valid_keys` still passes, then stashes
        # the flag on the resulting IndexDefinition; the SchemaCreation visitor appends the
        # keyword (ProgreSQL grammar `IndexStmt: ... where_clause opt_global` — GLOBAL is
        # the final token of CREATE [UNIQUE] INDEX). `t.index` rides the same path, because
        # `create_table` replays its collected indexes through `add_index`.
        #
        # Spanning-index PLACEMENT (progresql-validated rule — auto-derivable from the
        # inheritance tree active_record-mti tracks + the FK graph; may live here or in a
        # thin companion that reads the tree):
        #
        #   • inheritance / partition ROOT       → PRIMARY KEY (id) GLOBAL
        #   • FK-target sub-root WITH children   → UNIQUE (id) GLOBAL
        #   • FK-target LEAF                     → LOCAL UNIQUE (id)
        #         (auto-satisfied by the root GLOBAL PK; cheaper; keeps ON CONFLICT usable)
        #   • upgrade a leaf LOCAL → GLOBAL the moment it gains time-bucket children.
        #
        # Cross-child FKs need no new DSL: a standard add_foreign_key to a root resolves
        # into children automatically *because* the referenced index is GLOBAL (engine-side).
        # The only DSL primitive is therefore `global:` on the index/PK.
        #
        # Golden fixture this must reproduce: claudepilot db/structure.sql
        # (23 tables / 101 FKs / 3 spanning indexes).
        module SchemaStatements
          # TODO(agent): optional — auto-place GLOBAL/LOCAL from the inheritance + FK graph.

          def add_index_options(table_name, column_name, **options)
            global = options.delete(:global)
            index, algorithm, if_not_exists = super
            index.global = global if global
            [index, algorithm, if_not_exists]
          end

          # GLOBAL-aware index introspection (the read side of the schema-dump round-trip).
          #
          # Stock AR `indexes()` crashes on a fork GLOBAL index for two reasons, both fixed
          # here: (1) `pg_get_indexdef` appends the ` GLOBAL` keyword, which AR's \z-anchored
          # parse regex can't consume — the match fails and `expressions` comes back nil
          # ("undefined method 'scan' for nil"); (2) a GLOBAL index's key is padded with an
          # internal partseq discriminator column that reconstructs to a blank name.
          #
          # Only the fork path is reimplemented (mirrors ActiveRecord 8.1's #indexes —
          # re-sync on AR upgrades); vanilla PostgreSQL falls straight through to super.
          # The three deltas from stock are marked PROGRESQL below.
          def indexes(table_name)
            return super unless progresql?

            scope = quoted_scope(table_name)

            result = query(<<~SQL, "SCHEMA")
              SELECT distinct i.relname, d.indisunique, d.indkey, pg_get_indexdef(d.indexrelid),
                              pg_catalog.obj_description(i.oid, 'pg_class') AS comment, d.indisvalid,
                              pg_index_is_global(d.indexrelid) AS indisglobal,
                              ARRAY(
                                SELECT pg_get_indexdef(d.indexrelid, k + 1, true)
                                FROM generate_subscripts(d.indkey, 1) AS k
                                ORDER BY k
                              ) AS columns
              FROM pg_class t
              INNER JOIN pg_index d ON t.oid = d.indrelid
              INNER JOIN pg_class i ON d.indexrelid = i.oid
              LEFT JOIN pg_namespace n ON n.oid = t.relnamespace
              WHERE i.relkind IN ('i', 'I')
                AND d.indisprimary = 'f'
                AND t.relname = #{scope[:name]}
                AND n.nspname = #{scope[:schema]}
              ORDER BY i.relname
            SQL

            result.map do |row|
              index_name = row[0]
              unique = row[1]
              indkey = row[2].split(' ').map(&:to_i)
              inddef = row[3]
              comment = row[4]
              valid = row[5]
              # PROGRESQL: blessed predicate for "is this index GLOBAL".
              global = ActiveModel::Type::Boolean.new.cast(row[6])
              # PROGRESQL: reject the blank entry produced by a GLOBAL index's internal
              # partseq discriminator column (no-op for plain indexes).
              columns = decode_string_array(row[7])
                        .map { |c| unquote_pg_identifier(c) }
                        .reject(&:blank?)

              # PROGRESQL: tolerate the trailing GLOBAL keyword (WHERE made non-greedy so it
              # doesn't swallow it); the keyword itself is captured-and-ignored — `global`
              # above is the source of truth.
              using, expressions, include, nulls_not_distinct, where =
                inddef.scan(/ USING (\w+?) \((.+?)\)(?: INCLUDE \((.+?)\))?( NULLS NOT DISTINCT)?(?: WHERE (.+?))?( GLOBAL)?\z/m).flatten

              orders = {}
              opclasses = {}
              include_columns = include ? include.split(',').map { |c| unquote_pg_identifier(c) } : []

              if indkey.include?(0)
                columns = expressions
              else
                columns.reject! { |c| include_columns.include?(c) }

                expressions.scan(/(?<column>\w+)"?\s?(?<opclass>\w+_ops(_\w+)?)?\s?(?<desc>DESC)?\s?(?<nulls>NULLS (?:FIRST|LAST))?/).each do |column, opclass, desc, nulls|
                  opclasses[column] = opclass.to_sym if opclass
                  if nulls
                    orders[column] = [desc, nulls].compact.join(' ')
                  else
                    orders[column] = :desc if desc
                  end
                end
              end

              index = ActiveRecord::ConnectionAdapters::IndexDefinition.new(
                table_name,
                index_name,
                unique,
                columns,
                orders: orders,
                opclasses: opclasses,
                where: where,
                using: using.to_sym,
                include: include_columns.presence,
                nulls_not_distinct: nulls_not_distinct.present?,
                comment: comment.presence,
                valid: valid
              )
              index.global = global
              index
            end
          end

          # Make `global:` a recognized primary-key option so `create_table` accepts it and
          # routes it to TableDefinition#set_primary_key (which our TableDefinition extension
          # turns into a table-level PRIMARY KEY (...) GLOBAL). Without this, create_table's
          # option validation would reject the unknown key.
          def valid_primary_key_options
            super + [:global]
          end

          private

          # Mirrors the inline unquoting stock #indexes does; extracted only because the
          # PostgreSQL::Utils constant doesn't resolve from this module's nesting.
          def unquote_pg_identifier(column)
            ActiveRecord::ConnectionAdapters::PostgreSQL::Utils
              .unquote_identifier(column.strip.gsub('""', '"'))
          end
        end
      end
    end
  end
end
