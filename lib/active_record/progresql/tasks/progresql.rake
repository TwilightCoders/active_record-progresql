# frozen_string_literal: true

namespace :progresql do
  desc "Check every GLOBAL index on this database: structure (amcheck) and coverage (pageinspect). Exits 1 on damage or anything unmeasured. Records nothing."
  task index_integrity: :environment do
    integrity = ActiveRecord::ProgreSQL::IndexIntegrity
    verdicts = begin
      integrity.check_node(ActiveRecord::Base.connection, "local")
    rescue integrity::DiscoveryFailed => e
      abort("progresql:index_integrity — could not discover GLOBAL indexes (#{e.message}); nothing was checked")
    end
    puts "progresql:index_integrity — #{verdicts.size} GLOBAL index(es)"
    verdicts.each { |v| puts format("  %-22s %-36s %s", v.state.upcase, v.index, v.message || v.coverage&.dig("ratio")) }
    bad = verdicts.reject { |v| v.state == "clean" }
    abort("progresql:index_integrity — #{bad.size} index(es) not clean") if bad.any?
  end

  desc <<~DESC
    Rebuilds ONE hollow GLOBAL spanning index with a transaction-wrapped DROP + CREATE — the
    correct repair for the `hollow` verdict ActiveRecord::ProgreSQL::IndexIntegrity's coverage check reports.

    REINDEX on a GLOBAL index is version-dependent: below ProgreSQL 0.2.7 it rebuilds the index
    EMPTY, invisibly to bt_index_check. Check `SELECT progresql_version()` on the node you are
    about to touch. This task is the version-independent repair, operator-invoked only.

    Also unsafe against this tree on old builds: VACUUM FULL, CLUSTER and any rewriting ALTER.
    Reclaim space with plain VACUUM.

    max_parallel_maintenance_workers is pinned to 0 inside the transaction: a parallel CREATE
    INDEX on an inheritance root indexes the root's own rows twice.

    DRY RUN BY DEFAULT. Without CONFIRM=1 it prints the plan (dependent foreign keys, every
    statement, the lock warning) and changes nothing.

    Usage: bin/rails progresql:rebuild_global_index INDEX=entity_id_global
           bin/rails progresql:rebuild_global_index INDEX=entity_id_global CONFIRM=1
           bin/rails progresql:rebuild_global_index INDEX=data_pkey CONFIRM=1 CONFIRM_CONSTRAINT=1

    ENV:
      INDEX=<name>          the GLOBAL index to rebuild (required)
      CONFIRM=1             actually execute; without it this is a dry run
      CONFIRM_CONSTRAINT=1  additionally required for a constraint-backed index (data_pkey is a
                            PRIMARY KEY): dropping it cascades through every referencing foreign
                            key under an ACCESS EXCLUSIVE lock on the table
  DESC
  task rebuild_global_index: :environment do
    index = ENV["INDEX"].to_s
    abort("usage: INDEX=<name> bin/rails progresql:rebuild_global_index [CONFIRM=1] [CONFIRM_CONSTRAINT=1]") if index.empty?

    rebuilder = ActiveRecord::ProgreSQL::GlobalIndexRebuild.new
    plan = rebuilder.plan(index)

    puts "== progresql:rebuild_global_index — #{plan.index} on #{plan.table} =="
    puts "  definition: #{plan.definition}"
    puts "  constraint-backed: #{plan.constraint_backed? ? "YES (#{plan.constraint_name}, #{plan.constraint_type == 'p' ? 'PRIMARY KEY' : 'UNIQUE'})" : 'no'}"

    before = rebuilder.coverage(plan.index)
    puts "  coverage now: #{before ? "#{before[:verdict].to_s.upcase} — #{before[:summary]}" : 'unavailable'}"

    puts
    puts "  root referencing foreign keys (#{plan.foreign_keys.size}) — each is DROPPED and RE-ADDED inside the same transaction;"
    puts "  #{plan.derived_foreign_keys} fork-generated per-child companion constraint(s) cascade with them and are not listed:"
    if plan.foreign_keys.empty?
      puts "    (none)"
    else
      plan.foreign_keys.first(20).each { |fk| puts "    #{fk.table}.#{fk.name}: #{fk.definition}" }
      puts "    ... and #{plan.foreign_keys.size - 20} more" if plan.foreign_keys.size > 20
    end

    puts
    puts "  !! LOCK WARNING: this holds an ACCESS EXCLUSIVE lock on #{plan.table} for the whole"
    puts "  !! transaction — all readers and writers of #{plan.table} and every table inheriting"
    puts "  !! from it block until it commits. Re-adding #{plan.foreign_keys.size} root foreign key(s)"
    puts "  !! revalidates each against its referencing table. Schedule a window."
    puts

    puts "  statements (#{plan.statements.size}), all inside ONE transaction:"
    puts "    BEGIN;"
    plan.statements.first(8).each { |sql| puts "      #{sql};" }
    puts "      ... #{plan.statements.size - 8} more statement(s)" if plan.statements.size > 8
    puts "    COMMIT;"
    puts

    unless ENV["CONFIRM"] == "1"
      puts "DRY RUN — nothing was changed. Re-run with CONFIRM=1 to execute."
      next
    end

    result = begin
      rebuilder.execute!(index, confirm_constraint: ENV["CONFIRM_CONSTRAINT"] == "1")
    rescue ArgumentError => e
      abort("progresql:rebuild_global_index — REFUSED. #{e.message}")
    end

    puts "== RESULT (#{result.duration}s) =="
    puts result.headline
    puts
    if result.duplicate_key?
      abort("progresql:rebuild_global_index — DUPLICATE KEY. This is the answer to \"did anything slip through\": " \
            "yes. Resolve the duplicate rows before the index can be rebuilt. Nothing was changed.")
    end
    abort("progresql:rebuild_global_index — FAILED (see above). Nothing was changed.") unless result.ok
    puts "progresql:rebuild_global_index — OK."
  end
end

namespace :db do
  namespace :vanilla do
    desc "Dump the current schema with GLOBAL stripped (loadable on stock PostgreSQL) to VanillaSchemaBuilder.schema_path (default db/vanilla_schema.rb)."
    task dump: :environment do
      require "stringio"

      io = StringIO.new
      ActiveRecord::ProgreSQL::VanillaDump.enable! do
        ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, io)
      end

      path = ENV["VANILLA_SCHEMA"].presence || Rails.root.join(ActiveRecord::ProgreSQL::VanillaSchemaBuilder.schema_path)
      File.write(path, io.string)
      puts "wrote #{path} (#{io.string.lines.count} lines, #{io.string.scan(/create_table/).size} tables)"
      abort "db:vanilla:dump produced a schema that still contains GLOBAL — VanillaDump did not fully suppress it" if io.string.match?(/\bGLOBAL\b/)
    end

    desc <<~DESC
      Proves db/vanilla_schema.rb actually works: loads it into a scratch stock postgres:18
      (Docker, torn down after), then pg_dumps the result to VanillaSchemaBuilder.sql_path
      (default db/vanilla_schema.sql; VANILLA_SQL=path overrides, VANILLA_SCHEMA=path for the input).

      Requires: `docker` on PATH, db/vanilla_schema.rb already generated (run db:vanilla:dump first).
    DESC
    task build: :environment do
      builder = ActiveRecord::ProgreSQL::VanillaSchemaBuilder
      begin
        builder.build!(
          vanilla_schema_path: ENV["VANILLA_SCHEMA"].presence || Rails.root.join(ActiveRecord::ProgreSQL::VanillaSchemaBuilder.schema_path),
          output_path: ENV["VANILLA_SQL"].presence || Rails.root.join(builder.sql_path)
        )
      rescue builder::Error => e
        abort(e.message)
      end
    end
  end
end
