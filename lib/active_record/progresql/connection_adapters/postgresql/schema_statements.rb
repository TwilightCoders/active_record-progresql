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

          # Make `global:` a recognized primary-key option so `create_table` accepts it and
          # routes it to TableDefinition#set_primary_key (which our TableDefinition extension
          # turns into a table-level PRIMARY KEY (...) GLOBAL). Without this, create_table's
          # option validation would reject the unknown key.
          def valid_primary_key_options
            super + [:global]
          end
        end
      end
    end
  end
end
