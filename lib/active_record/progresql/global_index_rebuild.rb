# frozen_string_literal: true

require 'pg'

module ActiveRecord
  module ProgreSQL
    # Repairs a GLOBAL spanning index IndexIntegrity found `hollow`: a transaction-wrapped
    # DROP + CREATE, operator-invoked only (`bin/rails progresql:rebuild_global_index`). Kept out of
    # IndexIntegrity so the nightly sweep has no path to DDL.
    #
    # REINDEX on a GLOBAL index below ProgreSQL 0.2.7 rebuilds it empty, and bt_index_check cannot tell.
    #
    # One transaction, always: a DROP that commits before a failed CREATE leaves no unique index at all.
    # Foreign keys bind to the index they reference, so DROP INDEX is refused while any points at it;
    # the root FKs are dropped and re-added from pg_get_constraintdef inside the same transaction. That
    # holds an ACCESS EXCLUSIVE lock and revalidates every FK: schedule a window.
    #
    # A duplicate key is the finding, not an error: a hollow index stopped enforcing uniqueness, and a
    # failed CREATE names the duplicate and rolls everything back.
    class GlobalIndexRebuild
      UNIQUE_VIOLATION = "23505"
  
      # Never remove: a PARALLEL CREATE INDEX on an inheritance root with storage indexes the root's own
      # rows twice (reproduced: 553,341 entries for 300,000 rows). Uniqueness, bt_index_check and the
      # bloat ratio all still pass on the doubled index. Pinned unconditionally because roots grow past
      # the parallel-scan threshold on their own.
      PARALLEL_PIN_SQL = "SET LOCAL max_parallel_maintenance_workers = 0".freeze
  
      # Everything #execute! would do, built by read-only queries.
      Plan = Struct.new(:index, :table, :definition, :constraint_backed, :constraint_name,
                        :constraint_type, :foreign_keys, :derived_foreign_keys, :statements, keyword_init: true) do
        def constraint_backed?
          constraint_backed
        end
      end
  
      # One dependent foreign key, and the DDL to put it back.
      ForeignKey = Struct.new(:name, :table, :definition, keyword_init: true) do
        def drop_sql
          "ALTER TABLE #{table} DROP CONSTRAINT #{PG::Connection.quote_ident(name)}"
        end
  
        def add_sql
          "ALTER TABLE #{table} ADD CONSTRAINT #{PG::Connection.quote_ident(name)} #{definition}"
        end
      end
  
      Result = Struct.new(:index, :ok, :headline, :duplicate_key, :error_detail,
                          :before, :after, :duration, keyword_init: true) do
        def duplicate_key?
          duplicate_key
        end
      end
  
      def initialize(connection: ActiveRecord::Base.connection)
        @conn = connection
      end
  
      def plan(index)
        row = begin
          select_one(<<~SQL)
          SELECT i.indexrelid::regclass::text AS idx,
                 i.indrelid::regclass::text   AS tbl,
                 pg_get_indexdef(i.indexrelid) AS def,
                 c.conname                     AS conname,
                 c.contype                     AS contype
            FROM pg_index i
            LEFT JOIN pg_constraint c ON c.conindid = i.indexrelid AND c.contype IN ('p', 'u')
           WHERE i.indexrelid = #{quote(index)}::regclass
          SQL
        rescue StandardError => e
          # An unknown name raises at the ::regclass cast; normalised to one predictable failure.
          raise ArgumentError, "no such index: #{index} (#{e.message.lines.first.to_s.strip})"
        end
        raise ArgumentError, "no such index: #{index}" if row.nil?
  
        definition = row["def"]
        unless definition.to_s.match?(/\bGLOBAL\b/)
          raise ArgumentError, "#{index} is not a GLOBAL index (#{definition}) — this task rebuilds GLOBAL spanning indexes only"
        end
  
        fks = foreign_keys_depending_on(index)
        plan = Plan.new(index: row["idx"], table: row["tbl"], definition: definition,
                        constraint_backed: !row["conname"].to_s.empty?, constraint_name: row["conname"],
                        constraint_type: row["contype"], foreign_keys: fks,
                        derived_foreign_keys: derived_foreign_key_count(index))
        plan.statements = statements_for(plan)
        plan
      end
  
      # Root FKs only (`conparentid = 0`): dropping a root cascades its fork-generated per-child
      # companions and re-adding it regenerates them, so listing companions would fail on drop or
      # collide on re-add.
      def foreign_keys_depending_on(index)
        select_all(<<~SQL).map do |r|
          SELECT c.conname AS name, c.conrelid::regclass::text AS tbl, pg_get_constraintdef(c.oid) AS def
            FROM pg_constraint c
           WHERE c.contype = 'f' AND c.conindid = #{quote(index)}::regclass AND c.conparentid = 0
           ORDER BY c.conname
        SQL
          ForeignKey.new(name: r["name"], table: r["tbl"], definition: r["def"])
        end
      end
  
      # Per-child companion constraints, counted so the operator sees the real blast radius.
      def derived_foreign_key_count(index)
        select_one(<<~SQL)["n"].to_i
          SELECT count(*) AS n FROM pg_constraint
           WHERE contype = 'f' AND conindid = #{quote(index)}::regclass AND conparentid <> 0
        SQL
      end
  
      # A constraint-backed index (a PRIMARY KEY) goes through ALTER TABLE: DROP INDEX is refused.
      def statements_for(plan)
        drop_fks = plan.foreign_keys.map(&:drop_sql)
        add_fks = plan.foreign_keys.map(&:add_sql)
        # The pin goes first, inside the transaction — see PARALLEL_PIN_SQL.
        core =
          if plan.constraint_backed?
            [ "ALTER TABLE #{plan.table} DROP CONSTRAINT #{PG::Connection.quote_ident(plan.constraint_name)}",
              add_constraint_sql(plan) ]
          else
            [ "DROP INDEX #{PG::Connection.quote_ident(plan.index)}", plan.definition ]
          end
        [ PARALLEL_PIN_SQL ] + drop_fks + core + add_fks
      end
  
      # A PRIMARY KEY is re-added as a constraint (GLOBAL rides on it), columns from the original
      # definition.
      def add_constraint_sql(plan)
        cols = plan.definition[/USING btree \((.+?)\)/, 1]
        raise "cannot parse key columns out of #{plan.definition.inspect}" if cols.nil?
        kind = plan.constraint_type == "p" ? "PRIMARY KEY" : "UNIQUE"
        "ALTER TABLE #{plan.table} ADD CONSTRAINT #{PG::Connection.quote_ident(plan.constraint_name)} #{kind} (#{cols}) GLOBAL"
      end
  
      # `confirm_constraint:` is required for a constraint-backed index: dropping a PRIMARY KEY cascades
      # through every FK. Verified afterwards by coverage, never bt_index_check alone.
      def execute!(index, confirm_constraint: false)
        plan = plan(index)
        if plan.constraint_backed? && !confirm_constraint
          raise ArgumentError,
                "#{index} is backed by constraint #{plan.constraint_name} (#{plan.constraint_type == 'p' ? 'PRIMARY KEY' : 'UNIQUE'}) on #{plan.table}. " \
                "Rebuilding it drops and re-adds that constraint and #{plan.foreign_keys.size} dependent foreign key(s), under an " \
                "ACCESS EXCLUSIVE lock on #{plan.table} for the whole transaction. Re-run with CONFIRM_CONSTRAINT=1 once that window is scheduled."
        end
  
        before = coverage(plan.index)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  
        begin
          # requires_new, so this is a real BEGIN/COMMIT even inside a caller's transaction.
          @conn.transaction(requires_new: true) do
            plan.statements.each { |sql| @conn.execute(sql) }
          end
        rescue StandardError => e
          return failure_result(plan, e, before, started)
        end
  
        after = coverage(plan.index)
        elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(3)
  
        if after && after[:verdict].to_s != "ok"
          return Result.new(index: plan.index, ok: false, duplicate_key: false,
                            headline: "REBUILD COMPLETED BUT THE INDEX IS STILL NOT COVERED — coverage says #{after[:verdict]}: #{after[:summary]}. " \
                                      "Do NOT REINDEX. Escalate to the fork owner.",
                            before: before, after: after, duration: elapsed)
        end
  
        Result.new(index: plan.index, ok: true, duplicate_key: false,
                   headline: "#{plan.index} rebuilt and verified by coverage: #{after ? after[:summary] : 'coverage unavailable'}",
                   before: before, after: after, duration: elapsed)
      end
  
      # The transaction has already rolled back; the server's message names the duplicate key.
      def failure_result(plan, error, before, started)
        pg = pg_error_of(error)
        sqlstate = pg&.result&.error_field(PG::Result::PG_DIAG_SQLSTATE)
        detail = pg&.result&.error_field(PG::Result::PG_DIAG_MESSAGE_DETAIL)
        first_line = error.message.lines.first.to_s.strip
  
        headline =
          if sqlstate == UNIQUE_VIOLATION
            "DUPLICATE KEY — #{plan.index} could NOT be rebuilt because the data now contains duplicates. " \
            "Uniqueness was off for as long as the index was hollow, and something did slip through. " \
            "The transaction ROLLED BACK; nothing was changed. Server said: #{first_line}#{detail ? " DETAIL: #{detail}" : ''}"
          else
            "REBUILD FAILED (rolled back, nothing changed): #{first_line}#{detail ? " DETAIL: #{detail}" : ''}"
          end
  
        Result.new(index: plan.index, ok: false, duplicate_key: sqlstate == UNIQUE_VIOLATION,
                   headline: headline, error_detail: detail, before: before, after: nil,
                   duration: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(3))
      end
  
      # The same coverage measurement the nightly sweep uses.
      def coverage(index)
        reading = IndexIntegrity.measure_coverage(@conn, index)
        return nil if reading.nil?
        reading.to_h.transform_keys(&:to_sym).merge(verdict: reading.verdict, summary: reading.summary)
      end
  
      private
  
      def select_all(sql)
        @conn.select_all(sql).to_a
      end
  
      def select_one(sql)
        select_all(sql).first
      end
  
      def quote(val)
        @conn.quote(val)
      end
  
      def pg_error_of(e)
        cur = e
        10.times do
          return cur if cur.is_a?(PG::Error)
          cur = cur.cause
          break unless cur
        end
        nil
      end
    end
  end
end
