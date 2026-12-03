# frozen_string_literal: true

# ActiveRecord::Mesh dialect for the ProgreSQL fork.
#
# Loaded only when active_record-mesh is present, and registered from here, so neither gem
# depends on the other. active_record-mesh owns the generic multi-master machinery and knows
# nothing about spanning indexes; this file is the whole of what it needs to know, expressed
# through its Dialect::Base interface.
#
# The contract, agreed with active_record-mesh (its DESIGN.md §4):
#   * dispatch is a RUNTIME PROBE, never a config key — `dialect:` in mesh.yml is an assertion
#     doctor verifies, not a switch
#   * version-gate on `version(conn)`, never on the dialect name
#   * three severities, because "couldn't check" is not "checked and fine"
#   * repair is a PLAN with structured preconditions; nothing here executes anything
module ActiveRecord
  module ProgreSQL
    class MeshDialect < ::ActiveRecord::Mesh::Dialect::Base
      # `to_regproc` is the blessed fork-detection hook; `pg_index_partition` is the bootstrap
      # catalog every fork cluster has from initdb, so detection also works on builds predating
      # the function. Both are catalog lookups: no GLOBAL object needs to exist yet.
      PROBE_SQL = <<~SQL.freeze
        SELECT coalesce(to_regproc('progresql_version') IS NOT NULL, false)
            OR (to_regclass('pg_catalog.pg_index_partition') IS NOT NULL)
      SQL

      VERSION_SQL = "SELECT CASE WHEN to_regproc('progresql_version') IS NOT NULL " \
                    'THEN progresql_version() END'

      # pageinspect is how the invariant below is measured. pgstattuple is NOT used: it is
      # absent on at least one production fork build, and everything needed is in pageinspect.
      PAGEINSPECT_SQL = "SELECT to_regproc('bt_page_stats') IS NOT NULL"

      class << self
        def detect?(conn)
          truthy?(query_value(conn, PROBE_SQL))
        end

        # doctor hands us whatever it has for a node: an ActiveRecord connection for local, a
        # raw PG::Connection for a network peer, a Transport::Psql session for a DR over ssh.
        # active_record-mesh owns that branching (Dialect.query_value / .query_rows) because it
        # is transport knowledge, not dialect knowledge.
        #
        # Both return nil on failure rather than raising, so nil is meaningful here: it means
        # the question could not be asked, which for this dialect is :unverifiable and never a
        # pass. Handled explicitly at each call site rather than rescued.
        def query_value(conn, sql) = ::ActiveRecord::Mesh::Dialect.query_value(conn, sql)
        def query_rows(conn, sql)  = ::ActiveRecord::Mesh::Dialect.query_rows(conn, sql)

        def truthy?(value)
          [true, 't', 'true', 1, '1'].include?(value)
        end
      end

      def version(conn) = self.class.query_value(conn, VERSION_SQL)

      # pg_get_indexdef / pg_get_constraintdef append GLOBAL on the fork; a vanilla peer emits
      # the same definition without it. Normalising each node's text through its OWN dialect is
      # what lets SchemaCompare diff a fork primary against a vanilla DR.
      def normalize_constraint_def(text) = strip_global(text)
      def normalize_index_def(text)      = strip_global(text)

      # bt_index_check(heapallindexed => false) passes on a HOLLOW spanning index (measured on
      # 0.2.12: 300 rows missing, structural check clean). heapallindexed => true catches it on
      # 0.2.12 but refused on earlier builds. So a passing structural check is not evidence of
      # integrity here, and the generic layer must refuse to call this dialect healthy on that basis.
      def structural_check_sufficient? = false

      # The invariant: a unique index holding FEWER entries than its tree holds rows means those
      # rows are not indexed, so uniqueness is not enforced for them. There is no benign reading.
      # Adjacent identical entries break the btree ordering invariant.
      #
      # Measured by IndexIntegrity.measure_coverage, the one measure the nightly check uses too:
      # two checkers counting differently gave one index two numbers. Entries and rows come from
      # one statement, so they share one snapshot.
      def integrity_findings(conn, label:)
        unless self.class.truthy?(self.class.query_value(conn, PAGEINSPECT_SQL))
          return [unverifiable(label, 'pageinspect is not installed; the coverage invariant ' \
                                      'cannot be measured on this node')]
        end

        indexes = begin
          IndexIntegrity.discover_global_indexes(conn)
        rescue IndexIntegrity::DiscoveryFailed
          return [unverifiable(label, 'could not enumerate spanning indexes')]
        end

        # A peer is read through a role that is not a superuser, which pageinspect refuses; the
        # host's SECURITY DEFINER wrapper measures for it, as it does for the nightly check.
        via_function = IndexIntegrity.coverage_function_usable?(conn)
        indexes.map { |index_name| measure(conn, label, index_name, via_function) }
      end

      # A rebuild, and nothing else. Deliberately not executable from here: the auto-REINDEX
      # that hollowed two production indexes — and whose damage the structural check then
      # certified as clean — is why this interface has no repair!.
      #
      # :quiescent is unconditional. A duplicate index entry appeared on a live primary on
      # 2026-09-03 whose cause is still unidentified (three mechanisms ruled out by test; the WAL
      # segment was recycled before it could be read). Until that is understood, a rebuild under
      # concurrent writes is not something this dialect will describe as safe.
      def repair_plan(finding)
        return nil unless finding.respond_to?(:fail?) && finding.fail?

        index = finding.where
        ::ActiveRecord::Mesh::Dialect::Plan.new(
          statements: [
            "-- rebuild #{index}: DROP + CREATE, or for a constraint-backed index",
            "-- ALTER TABLE ... DROP CONSTRAINT + ADD ... GLOBAL. Wrap in ONE transaction so a",
            '-- failure rolls the drop back rather than leaving no index at all.',
            "-- The CREATE doubles as a duplicate audit: if rows violating uniqueness accumulated",
            '-- while the index was damaged, it refuses and names the key.'
          ],
          warnings: [
            'Rebuilding rebuilds from the heap, so any pre-existing duplicate entries are cleared.',
            'ADD CONSTRAINT ... USING INDEX cannot promote an existing spanning index (the ' \
            'discriminator is counted as a key column and fails the default-sorting check), so ' \
            'the constraint form necessarily builds a new index.'
          ],
          confirmations_required: ["Rebuild #{index}?"],
          preconditions: [:quiescent]
        )
      end

      # VanillaDump is a schema.rb TRANSFORM applied through ActiveRecord's dumper hooks
      # (it rewrites GLOBAL definitions as a vanilla peer can accept them), not a standalone
      # emitter that writes a whole schema to an IO. Wiring it to this interface needs the
      # dump path made callable programmatically; until then, say so rather than return
      # something that looks like a schema and is not one.
      def emit_schema_for(target_dialect, _io)
        raise ::ActiveRecord::Mesh::Dialect::Unsupported,
              "no schema emitter for #{target_dialect}" unless target_dialect.to_s == 'vanilla'

        raise ::ActiveRecord::Mesh::Dialect::Unsupported,
              'vanilla emission currently runs through the ActiveRecord schema-dumper hook ' \
              '(ProgreSQL::VanillaDump), not a standalone emitter; exposing it here is pending'
      end

      # Replays a vanilla schema.rb into a scratch stock postgres:18 and pg_dumps the result beside
      # it (schema.rb -> schema.sql): the proof that the DR can load it. Returns the SQL path;
      # raises VanillaSchemaBuilder::Error when the proof fails. See VanillaSchemaBuilder.
      def prove_schema(path)
        output = path.to_s.sub(/\.rb\z/, '') + '.sql'
        VanillaSchemaBuilder.build!(vanilla_schema_path: path.to_s, output_path: output)
        output
      end

      # A spanning index is skipped by the planner outright (plancat.c) — rows live in the
      # leaves, the root has no storage, and the appended discriminator makes the key shape
      # useless for planning. It therefore reports idx_scan = 0 forever. Any unused-index
      # heuristic must exclude these: dropping one silently removes cross-child uniqueness, and
      # because the planner never read it, no query gets slower to warn you.
      def planner_invisible_indexes(conn)
        IndexIntegrity.discover_global_indexes(conn)
      rescue IndexIntegrity::DiscoveryFailed
        []
      end

      private

      def strip_global(text) = text.is_a?(String) ? text.sub(/\s+GLOBAL\z/, '') : text

      # Names the role and route, so an unmeasured index says what to grant to whom.
      def measured_as(conn, via_function)
        role = IndexIntegrity.send(:run, conn, 'SELECT current_user AS role').first&.fetch('role', nil)
        route = if via_function then "through #{IndexIntegrity.coverage_function}"
                elsif IndexIntegrity.coverage_function then "#{IndexIntegrity.coverage_function} is missing or not executable by this role"
                else 'directly; no coverage_function is set'
                end
        "measured as role #{role || '?'}, #{route}"
      rescue StandardError
        'measuring role unknown'
      end

      def unverifiable(label, reason)
        ::ActiveRecord::Mesh::Dialect::Finding.new(
          severity: :unverifiable, where: label, message: reason,
          scope: 'component', latent_risk: true
        )
      end

      def measure(conn, label, index_name, via_function)
        reading = IndexIntegrity.measure_coverage(conn, index_name, via_function: via_function)
        where = "#{label}/#{index_name}"
        return unverifiable(where, "#{index_name}: #{reading.summary} (#{measured_as(conn, via_function)})") if reading.unmeasured?

        entries = reading.entries
        rows = reading.rows
        dups = reading.duplicate_pairs.to_i
        if entries < rows
          finding(:fail, where, "#{index_name}: #{rows - entries} of #{rows} rows are NOT indexed " \
                                '— cross-child uniqueness is not enforced for them')
        elsif dups.positive?
          finding(:fail, where, "#{index_name}: #{dups} duplicate index #{dups == 1 ? 'entry' : 'entries'} " \
                                '— breaks the btree ordering invariant')
        else
          finding(:pass, where, "#{index_name}: #{entries} entries for #{rows} rows")
        end
      end

      def finding(severity, where, message)
        ::ActiveRecord::Mesh::Dialect::Finding.new(
          severity: severity, where: where, message: message,
          scope: 'component', latent_risk: severity == :fail
        )
      end
    end
  end
end

ActiveRecord::Mesh::Dialect.register(:progresql, ActiveRecord::ProgreSQL::MeshDialect)
