# frozen_string_literal: true

module ActiveRecord
  module ProgreSQL
    # #22: a dumper OPTION, not a fork of the dumper — SchemaDumper checks
    # `VanillaDump.enabled?` at the two places GLOBAL syntax can appear (see
    # connection_adapters/postgresql/schema_dumper.rb) and, when on, emits a schema with no
    # fork-only syntax at all: `global: true` is dropped, and `synthesize_id_index?` is a
    # SAFETY NET for a table that relies on an ancestor's spanning GLOBAL constraint for its own
    # id-uniqueness with no local backup of its own.
    #
    # IMPORTANT, established while building this, not assumed up front: on THIS app's real
    # schema, that safety net never fires. `active_record-mti`'s own `create_table` override
    # (`inherit_indexes`) already runs `ALTER TABLE ... ADD PRIMARY KEY (id)` on every inherited
    # child UNCONDITIONALLY — independent of GLOBAL entirely. Verified directly: every one of
    # claudepilot's 21 MTI-descendant tables already carries a real local PK on the live dev DB.
    # So replaying a vanilla-mode dump THROUGH create_table (not reading it as inert text)
    # reproduces that side effect for free — no synthesis needed for a table built the normal
    # way. `synthesize_id_index?` only fires for a table that genuinely has no local PK/unique
    # index AND descends from a GLOBAL-covered ancestor — which does not occur anywhere in this
    # schema today, but IS exactly the real DR's actual historical condition: it was bootstrapped
    # some other way (not by replaying create_table through ActiveRecord), so it never got MTI's
    # automatic PK. Kept as defense against that exact failure mode recurring, not because the
    # current schema needs it. See vanilla_schema_dump_spec.rb's "genuinely NO local
    # id-uniqueness" group for how this is tested despite being unreachable via a normal fixture.
    #
    # Deliberately NOT a per-connection/thread-local — schema dumps run single-threaded,
    # start-to-finish, from a rake task; a plain module attribute is the simplest correct thing.
    # `.enable!` always restores the prior value in an `ensure`, so a raise mid-dump can't leave
    # vanilla mode stuck on for whatever runs next in the same process.
    module VanillaDump
      class << self
        def enabled?
          !!@enabled
        end

        def enable!
          previous = @enabled
          @enabled = true
          yield
        ensure
          @enabled = previous
        end

        # Rewrites one already-dumped `create_table ... do |t| ... end\n` block (the string
        # SchemaDumper#table produces) for vanilla output: strips the root-level `global: true`
        # create_table option (secondary `t.index ... global: true` lines never get this far —
        # SchemaDumper#index_parts already omits them at the source) and, if this table needs
        # one, injects a synthesized `t.index ["id"], unique: true` line.
        def transform(string, table_name, connection)
          string = string.sub(/, global: true(?=,| do)/, "")
          return string unless synthesize_id_index?(table_name, connection)

          string.sub(/\A(.*\n)(  end\n)\z/m) do
            "#{$1}    t.index [\"id\"], name: #{index_name_for(table_name).inspect}, unique: true\n#{$2}"
          end
        end

        def index_name_for(table_name)
          "#{table_name}_id_key"
        end

        # True when `table_name` relies ENTIRELY on an ancestor's GLOBAL spanning PK/index for
        # its own id-uniqueness — the exact gap vanilla PostgreSQL can't fill by itself, because
        # PRIMARY KEY / UNIQUE constraints are never inherited to child tables (only CHECK
        # constraints are). Un-synthesized, the emitted vanilla schema would silently reproduce
        # the 2026-07-29 21-table replica-identity incident this exists to prevent.
        #
        # In practice this returns false for every table in the current schema — see the module
        # doc above: active_record-mti's own create_table already guarantees a local PK on every
        # inherited child, so `own_id_index?` below is always true first. This only returns true
        # for a table that lost that guarantee some other way (the real DR's actual history).
        def synthesize_id_index?(table_name, connection)
          return false if own_id_index?(table_name, connection)

          ancestor = connection.parent_table(table_name)
          while ancestor
            return true if global_id_coverage?(ancestor, connection)
            ancestor = connection.parent_table(ancestor)
          end
          false
        end

        private

        # A local PRIMARY KEY or UNIQUE index on exactly `id`, already physically present on
        # THIS table's own relation (not inherited — Postgres never inherits these). Covers the
        # three "FK-target sub-root" tables (source/entity/evidence) that already carry their
        # own `t.index ["id"], unique: true, global: true` — after index_parts drops the
        # `global: true` fragment, that index alone is already sufficient; nothing to add.
        def own_id_index?(table_name, connection)
          return true if connection.primary_keys(table_name) == [ "id" ]

          connection.indexes(table_name).any? { |i| i.unique && i.columns == [ "id" ] }
        end

        # True if `table_name` itself is the physical owner of a GLOBAL PK or GLOBAL unique
        # index that spans `id`. Raises rather than guessing if the global construct covers
        # anything other than a plain single-column `id` — a confidently-wrong vanilla schema
        # is worse than a loud failure telling a human to extend this.
        def global_id_coverage?(table_name, connection)
          if connection.respond_to?(:primary_key_global?) && connection.primary_key_global?(table_name)
            pk = connection.primary_keys(table_name)
            assert_id_only!(table_name, "PRIMARY KEY", pk)
            return true
          end

          global_index = connection.indexes(table_name).find { |i| i.respond_to?(:global?) && i.global? }
          return false unless global_index

          assert_id_only!(table_name, "index #{global_index.name}", global_index.columns)
          true
        end

        def assert_id_only!(table_name, what, columns)
          return if Array(columns) == [ "id" ]

          raise ActiveRecord::ProgreSQL::Error,
            "vanilla schema dump: #{table_name}'s GLOBAL #{what} covers #{columns.inspect}, not just [\"id\"] — " \
            "the synthesized-index translation only knows how to replace a single-column id spanning " \
            "constraint. Extend ActiveRecord::ProgreSQL::VanillaDump before dumping this schema, rather " \
            "than emitting a schema that's silently missing this table's real uniqueness guarantee."
        end
      end
    end
  end
end
