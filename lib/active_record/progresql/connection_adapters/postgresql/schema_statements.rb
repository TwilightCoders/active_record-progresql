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
          # internal partseq discriminator column with no usable name.
          #
          # Only the fork path is reimplemented (mirrors ActiveRecord 8.1's #indexes —
          # re-sync on AR upgrades); vanilla PostgreSQL falls straight through to super.
          # The deltas from stock are marked PROGRESQL below; user columns come from the
          # blessed pg_index_global_columns() so we don't couple to the padding layout.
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
                              ) AS columns,
                              pg_index_global_columns(d.indexrelid) AS user_columns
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
              # PROGRESQL: take the user-facing columns from the blessed pg_index_global_columns
              # (which excludes the GLOBAL index's internal partseq discriminator); it's NULL
              # for expression keys, so fall back to AR's per-column reconstruction there.
              user_columns = decode_string_array(row[8]) if row[8].present?
              columns =
                if user_columns.present?
                  user_columns.map { |c| unquote_pg_identifier(c) }
                else
                  decode_string_array(row[7]).map { |c| unquote_pg_identifier(c) }
                end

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

          # GLOBAL-aware unique-constraint introspection. Stock #unique_constraints names columns
          # from pg_constraint.conkey, which on a GLOBAL constraint also holds the internal partseq
          # discriminator (tableoid), and has no notion of GLOBAL: `UNIQUE (id) GLOBAL` dumped as
          # `t.unique_constraint ["id", "tableoid"]`, which reloads as a LOCAL constraint. A GLOBAL
          # one takes its columns from pg_index_global_columns(conindid) and carries `global: true`.
          def unique_constraints(table_name)
            constraints = super
            return constraints unless progresql?

            scope = quoted_scope(table_name)
            global = query(<<~SQL, 'SCHEMA').to_h { |name, cols| [name, decode_string_array(cols)] }
              SELECT c.conname, pg_index_global_columns(c.conindid)
              FROM pg_constraint c
              JOIN pg_class t ON t.oid = c.conrelid
              JOIN pg_namespace n ON n.oid = t.relnamespace
              WHERE c.contype = 'u'
                AND pg_index_is_global(c.conindid)
                AND t.relname = #{scope[:name]}
                AND n.nspname = #{scope[:schema]}
            SQL
            return constraints if global.empty?

            constraints.map do |uc|
              next uc unless global.key?(uc.name)

              columns = global[uc.name].map { |c| unquote_pg_identifier(c) }
              uc.class.new(uc.table_name, columns, uc.options.merge(global: true))
            end
          end

          # Make `global:` a recognized primary-key option so `create_table` accepts it and
          # routes it to TableDefinition#set_primary_key (which our TableDefinition extension
          # turns into a table-level PRIMARY KEY (...) GLOBAL). Without this, create_table's
          # option validation would reject the unknown key.
          def valid_primary_key_options
            super + [:global]
          end

          # GLOBAL-aware primary-key introspection. Stock #primary_keys joins pg_attribute on
          # `attnum = ANY(indkey)`, which on a GLOBAL PK also matches the internal partseq
          # discriminator (a negative attnum that resolves to the `tableoid` system column),
          # yielding a bogus composite like ["id", "tableoid"]. For a global PK we take the
          # real user columns from pg_index_global_columns(conindid); otherwise fall through.
          def primary_keys(table_name)
            return super unless progresql?

            scope = quoted_scope(table_name)
            user_columns = query_values(<<~SQL, 'SCHEMA')
              SELECT unnest(pg_index_global_columns(con.conindid))
              FROM pg_constraint con
              JOIN pg_class t ON t.oid = con.conrelid
              JOIN pg_namespace n ON n.oid = t.relnamespace
              WHERE con.contype = 'p'
                AND pg_index_is_global(con.conindid)
                AND t.relname = #{scope[:name]}
                AND n.nspname = #{scope[:schema]}
            SQL

            user_columns.presence || super
          end

          # True when the table's primary key is a GLOBAL spanning constraint. Resolves the
          # PK's backing index via pg_constraint.conindid and asks the blessed predicate.
          def primary_key_global?(table_name)
            return false unless progresql?

            scope = quoted_scope(table_name)
            query_value(<<~SQL, 'SCHEMA') == true
              SELECT coalesce(pg_index_is_global(con.conindid), false)
              FROM pg_constraint con
              JOIN pg_class t ON t.oid = con.conrelid
              JOIN pg_namespace n ON n.oid = t.relnamespace
              WHERE con.contype = 'p'
                AND t.relname = #{scope[:name]}
                AND n.nspname = #{scope[:schema]}
            SQL
          end

          # Surface a global primary key as a `create_table … global: true` option so the
          # schema dumper round-trips it (the dumper renders #table_options on the
          # create_table line; on reload `global:` is consumed via #valid_primary_key_options).
          def table_options(table_name)
            options = super || {}
            options[:global] = true if primary_key_global?(table_name)
            options
          end

          # GLOBAL-aware foreign key introspection. A `add_foreign_key` referencing a
          # GLOBAL-indexed root (see the module doc above — "Cross-child FKs need no new
          # DSL") makes the engine synthesize one companion pg_constraint per MTI/partition
          # child of the referenced table, so the reference validates against whichever
          # child actually holds the row. Those companions are real constraints — Postgres
          # marks them exactly like native partition-inherited constraints, with
          # conparentid pointing back at the constraint they were derived from (conislocal
          # goes false, coninhcount goes to 1) — but stock AR's #foreign_keys has no notion
          # of "derived" and returns every contype='f' row it finds. A schema dump then
          # emits the companion as if it were an independent add_foreign_key, and replaying
          # that dump against an empty database aborts with PG::DuplicateObject the moment
          # the second line runs, because the FIRST line already recreated the companion as
          # a side effect (mirrors the entity_type CHECK-constraint case: an inherited copy
          # kept alive by conislocal isn't independently re-addable).
          #
          # Fix: reuse stock's full parse (name/column/on_delete/etc. all still correct),
          # then drop any FK whose pg_constraint row has conparentid <> 0 — i.e. keep only
          # the canonical constraints a migration/dumper should ever talk about.
          def foreign_keys(table_name)
            fks = super
            return fks unless progresql?

            scope = quoted_scope(table_name)
            derived_names = query_values(<<~SQL, "SCHEMA")
              SELECT c.conname
              FROM pg_constraint c
              JOIN pg_class t ON c.conrelid = t.oid
              JOIN pg_namespace n ON c.connamespace = n.oid
              WHERE c.contype = 'f'
                AND c.conparentid <> 0
                AND t.relname = #{scope[:name]}
                AND n.nspname = #{scope[:schema]}
            SQL
            return fks if derived_names.empty?

            fks.reject { |fk| derived_names.include?(fk.name) }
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
