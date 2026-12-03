# frozen_string_literal: true

require 'pg'

module ActiveRecord
  module ProgreSQL
    # Checks every GLOBAL spanning index on one connection. Detects only; it issues no DDL. The
    # repair is GlobalIndexRebuild, operator-invoked. A mesh-wide sweep over every node, with
    # alarms, is MeshIndexIntegrity (loaded only with active_record-mesh).
    #
    # Never REINDEX a GLOBAL index on ProgreSQL below 0.2.7: it rebuilds it empty, and
    # bt_index_check still reports it clean. VACUUM FULL, CLUSTER and any rewriting ALTER share the
    # same root cause; reclaim space with plain VACUUM.
    #
    # Two checks per index: bt_index_check (is the tree well-formed) and coverage from pageinspect
    # (leaf entries against the heap rows of the index's whole inheritance tree), because a
    # structurally valid tree can be missing rows. States:
    #   clean                 structure ok and coverage sane
    #   corrupt               bt_index_check raised
    #   hollow                fewer entries than rows: uniqueness is off for the rest
    #   bloated               entries far beyond rows and what dead items explain (the fork's
    #                         accumulation bug)
    #   unavailable           could not run bt_index_check (extension or EXECUTE grant missing)
    #   coverage_unavailable  structure ok, coverage not measured: never read as clean
    # hollow and bloated need opposite remedies, so neither is folded into corrupt.
    module IndexIntegrity
      # Discovery failing must surface, never read as "no indexes, no problems".
      DiscoveryFailed = Class.new(StandardError)

      # The fork's own answer, never a text match on the definition: a name, or a partial index's
      # predicate, can say GLOBAL. Names unquoted, as alarms are keyed. A server without the
      # function (vanilla PostgreSQL) cannot hold a GLOBAL index at all.
      GLOBAL_FUNCTION_SQL = "SELECT to_regproc('pg_catalog.pg_index_is_global') IS NOT NULL AS present"
      GLOBAL_INDEXES_SQL = <<~SQL.freeze
        SELECT c.relname AS indexname
          FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
         WHERE pg_index_is_global(i.indexrelid)
         ORDER BY 1
      SQL
      INSUFFICIENT_PRIVILEGE = '42501'

      # Damaged states. `unavailable` is not one: being unable to look is not evidence of damage.
      DAMAGE_STATES = %w[corrupt hollow bloated].freeze

      # Entries/rows above this reads as a defect, not MVCC churn: healthy indexes measure ~1.09x
      # and a doubled parallel build ~1.84-1.99x. A doubled build on a root holding few of its
      # tree's rows stays near 1.0x, so the build-time pin in GlobalIndexRebuild is the real defence.
      COVERAGE_BLOAT_RATIO = 1.5

      # THE coverage measure, for this check and the doctor's alike: the heap TIDs the index's live
      # leaf entries point at, against the rows of its whole tree, in ONE statement so both halves
      # share a snapshot. Measured against bt_index_check(heapallindexed => true) on a real GLOBAL
      # tree hollowed by 300 rows (2026-12-03): this read 100,400 entries for 100,700 rows, exactly
      # the 300 heapallindexed refused on. Two other counts get it wrong:
      #   * sum(live_items) includes the high key every non-rightmost leaf carries: it read
      #     100,674, so an index short by fewer rows than it has leaf pages reads as covered.
      #   * counting every leaf item includes items already marked dead: on a churned tree it read
      #     103,677 entries against 47,368 live ones, so dead items stand in for missing rows.
      # A posting list (deduplication) carries several TIDs in one item; each is counted.
      # Block 0 is the metapage.
      COVERAGE_SQL = <<~SQL.freeze
        WITH leaf AS (
          SELECT b, s.btpo_next, s.dead_items
            FROM generate_series(1, pg_relation_size(%<idx>s::regclass) / 8192 - 1) b
            CROSS JOIN LATERAL bt_page_stats(%<idx>s, b) s
           WHERE s.type = 'l'
        ), items AS (
          SELECT l.btpo_next, i.itemoffset, i.dead, i.data, i.ctid, i.tids,
                 lag(i.data) OVER (PARTITION BY l.b ORDER BY i.itemoffset) AS prev_data,
                 lag(i.ctid) OVER (PARTITION BY l.b ORDER BY i.itemoffset) AS prev_ctid
            FROM leaf l CROSS JOIN LATERAL bt_page_items(%<idx>s, l.b) i
        )
        SELECT coalesce(sum(coalesce(cardinality(tids), 1))
                          FILTER (WHERE NOT dead AND NOT (btpo_next <> 0 AND itemoffset = 1)), 0)::bigint AS entries,
               (SELECT count(*) FROM leaf)::bigint                                         AS leaf_pages,
               (SELECT coalesce(sum(dead_items), 0) FROM leaf)::bigint                     AS dead_items,
               count(*) FILTER (WHERE data = prev_data AND ctid = prev_ctid)::bigint      AS duplicate_pairs,
               (SELECT count(*) FROM %<table>s)::bigint                                    AS rows
          FROM items
      SQL

      # An inheritance scan (no ONLY) counts the whole tree transitively.
      HEAP_ROWS_SQL = 'SELECT count(*)::bigint AS rows FROM %<table>s'

      # Dead tuples from the stats view, which can be badly stale: only ever used to excuse excess.
      DEAD_TUPLES_SQL = <<~SQL.freeze
        WITH RECURSIVE tree AS (
          SELECT c.oid FROM pg_class c WHERE c.oid = %<table>s::regclass
          UNION
          SELECT i.inhrelid FROM pg_inherits i JOIN tree t ON i.inhparent = t.oid
        )
        SELECT coalesce(sum(st.n_dead_tup), 0)::bigint AS dead_tuples
          FROM tree JOIN pg_stat_user_tables st ON st.relid = tree.oid
      SQL

      Verdict = Struct.new(:node, :index, :state, :message, :coverage, keyword_init: true) do
        def to_h
          { node: node, index: index, state: state, message: message, coverage: coverage }.compact
        end
      end

      # The measured numbers behind a coverage reading, carried into an alarm so nobody re-measures.
      # `duplicate_pairs`: adjacent identical entries, which break the btree ordering invariant;
      # nil when the measurement could not see items (the host wrapper reports page stats only).
      CoverageReading = Struct.new(:entries, :rows, :leaf_pages, :dead_items, :dead_tuples, :duplicate_pairs,
                                   :verdict, :reason, keyword_init: true) do
        # The measurement did not happen. Not a synonym for "nothing wrong".
        def self.unmeasured(reason)
          new(verdict: :unmeasured, reason: reason)
        end

        def unmeasured?
          verdict == :unmeasured
        end

        def ratio
          return nil if unmeasured? || rows.to_i.zero?

          (entries.to_f / rows).round(4)
        end

        def to_h
          { 'entries' => entries, 'rows' => rows, 'leaf_pages' => leaf_pages, 'dead_items' => dead_items,
            'dead_tuples' => dead_tuples, 'duplicate_pairs' => duplicate_pairs, 'ratio' => ratio,
            'verdict' => verdict.to_s, 'reason' => reason }.compact
        end

        def summary
          case verdict
          when :unmeasured then "coverage COULD NOT BE MEASURED: #{reason}"
          when :hollow
            "#{rows - entries} of #{rows} row(s) are NOT in the index (#{entries} entries, ratio #{ratio}) " \
              '— uniqueness is OFF for them'
          when :bloated
            "#{entries} entries against #{rows} row(s) (ratio #{ratio}), beyond the #{dead_items} dead index " \
              "item(s) and #{dead_tuples} unvacuumed dead tuple(s) that would explain it"
          else "#{entries} entries against #{rows} row(s) (ratio #{ratio})"
          end
        end
      end

      class << self
        # A SECURITY DEFINER wrapper returning (entries, leaf_pages, dead_items) for one index, for
        # a role that is not a superuser: pageinspect refuses every non-superuser in C, so a GRANT
        # on bt_page_stats does nothing. The host creates it and names it here, with its signature
        # ("public.app_index_coverage(regclass)"). nil: coverage is measured directly, which only
        # a superuser can do; any other role reads as unmeasured.
        attr_accessor :coverage_function

        attr_writer :logger

        def logger
          @logger || ActiveRecord::Base.logger
        end
      end

      module_function

      # What a (previous, current) state pair surfaces as. nil previous seeds silently.
      def transition(previous_state, current_state)
        return nil if previous_state.nil?
        return :new_corruption if previous_state != 'corrupt' && current_state == 'corrupt'
        return :new_hollow if previous_state != 'hollow' && current_state == 'hollow'
        return :new_bloat if previous_state != 'bloated' && current_state == 'bloated'
        return :fixed if DAMAGE_STATES.include?(previous_state) && current_state == 'clean'

        nil
      end

      # Coverage verdict from measured numbers: `entries` are live index entries without high keys
      # (see COVERAGE_SQL), so entries < rows is exactly "rows the index does not hold". :bloated
      # needs both the ratio and excess beyond what dead items, dead tuples and page overhead
      # explain. rows == 0 is :ok.
      def coverage_verdict(entries:, rows:, leaf_pages: 0, dead_items: 0, dead_tuples: 0)
        entries = entries.to_i
        rows = rows.to_i
        return :hollow if rows.positive? && entries < rows
        return :ok unless rows.positive?

        explained = dead_items.to_i + dead_tuples.to_i + [leaf_pages.to_i - 1, 0].max
        return :bloated if entries > rows * COVERAGE_BLOAT_RATIO && (entries - rows) > explained

        :ok
      end

      # Precedence: corrupt > hollow > bloated > unavailable > coverage_unavailable > clean. A
      # structurally clean index whose coverage was not measured is never `clean`: bt_index_check
      # is exactly what passes a hollow index.
      def combined_state(structural_state, coverage_verdict)
        return 'corrupt' if structural_state == 'corrupt'
        return 'hollow' if coverage_verdict == :hollow
        return 'bloated' if coverage_verdict == :bloated
        return 'unavailable' if structural_state == 'unavailable'
        return 'coverage_unavailable' if coverage_verdict == :unmeasured

        structural_state
      end

      # Each state names its own remedy: a bloated index must not be sent through the rebuild.
      def damage_reason(kind, verdict)
        where = "#{verdict.node}:#{verdict.index}"
        case kind
        when :new_hollow
          "#{where} is HOLLOW — #{verdict.message}. bt_index_check reports this index as clean; " \
            'it is structure-only and cannot see missing entries. Remedy: transaction-wrapped DROP+CREATE ' \
            'via `bin/rails progresql:rebuild_global_index` (operator-invoked). REINDEX is safe on ProgreSQL ' \
            '0.2.7+ and SILENTLY EMPTIES a spanning index on anything older — check ' \
            '`SELECT progresql_version()` on THAT node before reaching for it.'
        when :new_bloat
          "#{where} is BLOATED — #{verdict.message}. This is the fork's entry-accumulation bug, the one " \
            'that ends in a page-split SIGABRT. Remedy: vacuum the tree and escalate to the fork owner; ' \
            'do NOT rebuild and do NOT REINDEX.'
        else
          "#{where} NEW corruption detected: #{verdict.message}"
        end
      end

      # Every GLOBAL index on `conn`, each with its verdict. If amcheck cannot be used every index
      # degrades to "unavailable" rather than raising. Raises DiscoveryFailed when the indexes
      # cannot be listed.
      def check_node(conn, label)
        indexes = discover_global_indexes(conn)
        structural_ok = ensure_amcheck(conn)
        coverage_reason = pageinspect_unavailable_reason(conn, label)
        via_function = coverage_reason.nil? && coverage_function_usable?(conn)

        indexes.map do |idx|
          base = if structural_ok
                   check_index(conn, label, idx)
                 else
                   Verdict.new(node: label, index: idx, state: 'unavailable', message: "amcheck extension unavailable on #{label}")
                 end
          reading = coverage_reason ? CoverageReading.unmeasured(coverage_reason) : measure_coverage(conn, idx, via_function: via_function)
          apply_coverage(label, idx, base, reading)
        end
      end

      # No path returns the structural verdict untouched: unmeasured becomes `coverage_unavailable`.
      def apply_coverage(label, idx, base, reading)
        state = combined_state(base.state, reading.verdict)
        message = if reading.unmeasured? || (DAMAGE_STATES.include?(state) && state != 'corrupt')
                    "#{label}:#{idx} #{reading.summary}"
                  else
                    base.message
                  end
        Verdict.new(node: label, index: idx, state: state, message: message, coverage: reading.to_h)
      end

      # Never nil: a failure comes back as an :unmeasured reading carrying its reason. Through the
      # host's wrapper, which returns page stats only, entries are live_items less the one high key
      # on every non-rightmost leaf: the same number COVERAGE_SQL counts item by item, except that a
      # posting list counts once.
      def measure_coverage(conn, idx, via_function: false)
        table = index_table(conn, idx)
        return CoverageReading.unmeasured("could not resolve the table behind #{idx}") if table.nil?

        lit = quote_literal(conn, idx)
        table_sql = quote_ident_qualified(table)
        cov = if via_function
                fn = IndexIntegrity.coverage_function.sub(/\(.*\)\z/, '')
                row = run(conn, "SELECT entries, leaf_pages, dead_items FROM #{fn}(#{lit}::regclass)").first
                row && row.merge('entries' => row['entries'].to_i - [row['leaf_pages'].to_i - 1, 0].max,
                                 'rows' => run(conn, format(HEAP_ROWS_SQL, table: table_sql)).first['rows'],
                                 'duplicate_pairs' => nil)
              else
                run(conn, format(COVERAGE_SQL, idx: lit, table: table_sql)).first
              end
        return CoverageReading.unmeasured("the coverage measurement returned no rows for #{idx}") if cov.nil?

        dead = run(conn, format(DEAD_TUPLES_SQL, table: quote_literal(conn, table))).first
        entries = cov['entries'].to_i
        leaf_pages = cov['leaf_pages'].to_i
        dead_items = cov['dead_items'].to_i
        row_count = cov['rows'].to_i
        dead_tuples = dead ? dead['dead_tuples'].to_i : 0

        CoverageReading.new(
          entries: entries, rows: row_count, leaf_pages: leaf_pages, dead_items: dead_items, dead_tuples: dead_tuples,
          duplicate_pairs: cov['duplicate_pairs']&.to_i,
          verdict: coverage_verdict(entries: entries, rows: row_count, leaf_pages: leaf_pages,
                                    dead_items: dead_items, dead_tuples: dead_tuples)
        )
      rescue StandardError => e
        IndexIntegrity.logger&.warn("[IndexIntegrity] coverage unmeasurable for #{idx}: #{e.message.lines.first&.strip}")
        CoverageReading.unmeasured(e.message.lines.first.to_s.strip)
      end

      # The table an index is defined on — the root of the tree its entries span.
      def index_table(conn, idx)
        row = run(conn, "SELECT indrelid::regclass::text AS tbl FROM pg_index WHERE indexrelid = #{quote_literal(conn, idx)}::regclass").first
        row && row['tbl']
      end

      # indrelid::regclass::text is already a quoted identifier; the guard rejects anything else.
      def quote_ident_qualified(table)
        raise ArgumentError, "unexpected table identifier: #{table.inspect}" unless table =~ /\A[A-Za-z0-9_."$ ]+\z/

        table
      end

      # nil when pageinspect is usable, otherwise why not (the verdict's message).
      def pageinspect_unavailable_reason(conn, label)
        run(conn, 'CREATE EXTENSION IF NOT EXISTS pageinspect')
        nil
      rescue StandardError => e
        reason = "pageinspect unavailable on #{label}: #{e.message.lines.first&.strip}"
        IndexIntegrity.logger&.warn("[IndexIntegrity] #{reason}")
        reason
      end

      # True when this role can measure coverage through the host's wrapper; false sends it to
      # bt_page_stats directly, which works only for a superuser and otherwise reads as unmeasured.
      def coverage_function_usable?(conn)
        fn = IndexIntegrity.coverage_function or return false
        lit = quote_literal(conn, fn)
        value = run(conn, <<~SQL).first&.fetch('usable', nil)
          SELECT CASE WHEN to_regprocedure(#{lit}) IS NULL THEN false
                      ELSE has_function_privilege(to_regprocedure(#{lit}), 'EXECUTE') END AS usable
        SQL
        [true, 't'].include?(value)
      rescue StandardError
        false
      end

      # An empty result means the node has no GLOBAL indexes (a vanilla DR); a caller with a
      # baseline cross-checks it. The one discovery for this check and the doctor's alike.
      def discover_global_indexes(conn)
        present = run(conn, GLOBAL_FUNCTION_SQL).first&.fetch('present', nil)
        return [] unless [true, 't'].include?(present)

        run(conn, GLOBAL_INDEXES_SQL).map { |r| r['indexname'] }
      rescue StandardError => e
        raise DiscoveryFailed, e.message.lines.first.to_s.strip
      end

      def ensure_amcheck(conn)
        run(conn, 'CREATE EXTENSION IF NOT EXISTS amcheck')
        true
      rescue StandardError => e
        IndexIntegrity.logger&.warn("[IndexIntegrity] amcheck unavailable: #{e.message.lines.first&.strip}")
        false
      end

      def check_index(conn, label, idx)
        # In FROM, so the void result is a row rather than a column ActiveRecord cannot type.
        run(conn, "SELECT 1 AS checked FROM bt_index_check(quote_ident(#{quote_literal(conn, idx)})::regclass)")
        Verdict.new(node: label, index: idx, state: 'clean', message: nil)
      rescue StandardError => e
        pg_err = pg_error_of(e)
        if pg_err&.result&.error_field(PG::Result::PG_DIAG_SQLSTATE) == INSUFFICIENT_PRIVILEGE
          Verdict.new(node: label, index: idx, state: 'unavailable',
                      message: "permission denied running bt_index_check on #{label}: #{e.message.lines.first&.strip}")
        else
          detail = pg_err&.result&.error_field(PG::Result::PG_DIAG_MESSAGE_DETAIL)
          Verdict.new(node: label, index: idx, state: 'corrupt',
                      message: [e.message.lines.first&.strip, detail].compact.join(' DETAIL: '))
        end
      end

      # An ActiveRecord connection, a raw PG::Connection, or anything answering #query(sql) with
      # row hashes (a mesh transport's psql session).
      def run(conn, sql)
        if conn.is_a?(PG::Connection) then conn.exec(sql).to_a
        elsif conn.respond_to?(:select_all) then conn.select_all(sql).to_a
        else conn.query(sql).to_a
        end
      end

      def quote_literal(conn, val)
        if conn.is_a?(PG::Connection) then conn.escape_literal(val)
        elsif conn.respond_to?(:quote) then conn.quote(val)
        else "'#{val.to_s.gsub("'", "''")}'"
        end
      end

      # Unwrap to the PG::Error under ActiveRecord's StatementInvalid to read SQLSTATE and DETAIL.
      def pg_error_of(error)
        cur = error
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
