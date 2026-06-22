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
        #   add_index :entity, :id, unique: true, global: true             # UNIQUE (id) GLOBAL
        #   t.index :id, unique: true, global: true
        #
        # `global: true` appends the GLOBAL keyword to the generated PRIMARY KEY / UNIQUE /
        # index DDL. Omitted (the default) → a normal LOCAL index, unchanged behavior.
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
          # TODO(agent): honor `global: true` in index DDL generation.
          # TODO(agent): support a global primary key on create_table.
          # TODO(agent): optional — auto-place GLOBAL/LOCAL from the inheritance + FK graph.
        end
      end
    end
  end
end
