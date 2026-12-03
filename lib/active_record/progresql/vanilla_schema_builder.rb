# frozen_string_literal: true

require "open3"
require "securerandom"

module ActiveRecord
  module ProgreSQL
    # Proves db/vanilla_schema.rb by replaying it into a scratch vanilla postgres:18 container (the
    # DR's version), stripping foreign keys, and pg_dumping the result to SQL. Replay, not a text read:
    # active_record-mti's create_table adds each child's local primary key as a side effect.
    # Container name and host port are random per call, so back-to-back builds never collide.
    #
    # Failures RAISE Error; only the rake task turns one into an exit. An `abort` here ended the
    # whole web/api spec run: RSpec does not rescue SystemExit, so on 2026-11-14 a scratch container
    # slow to start under load stopped the suite after 287 of ~4,260 examples.
    module VanillaSchemaBuilder
      module_function
  
      Error = Class.new(StandardError)
  
      class << self
        # How the schema is replayed into the scratch server: a command that takes one Ruby script
        # argument and runs it with the app (and its gems) loaded. Replaying in a separate process
        # keeps this process's connection pool off a container about to be torn down.
        attr_writer :replay_command
  
        def replay_command = @replay_command || %w[bin/rails runner]
  
        # Leaked containers (a hard kill before `ensure`) share this prefix, so they can be found.
        attr_writer :container_prefix
  
        def container_prefix = @container_prefix || "progresql_vanilla_schema_scratch"

        # Where db:vanilla:dump writes the vanilla schema.rb and db:vanilla:build writes the
        # proven SQL, relative to the app root. VANILLA_SCHEMA= and VANILLA_SQL= override per run.
        attr_writer :schema_path, :sql_path

        def schema_path = @schema_path || "db/vanilla_schema.rb"
        def sql_path = @sql_path || "db/vanilla_schema.sql"
      end
  
      IMAGE = "postgres:18"
      DBNAME = "vanilla_schema_scratch"
      PASSWORD = "scratch"
  
      def build!(vanilla_schema_path:, output_path:)
        fail_build!("db:vanilla:build: docker not found on PATH") unless docker_available?
        fail_build!("db:vanilla:build: #{vanilla_schema_path} does not exist — run db:vanilla:dump first") unless File.exist?(vanilla_schema_path)
  
        container = "#{VanillaSchemaBuilder.container_prefix}_#{SecureRandom.hex(6)}"
        port = start_container!(container)
        wait_for_ready!(container)
        replay_schema!(container, port, vanilla_schema_path)
        stripped = strip_foreign_keys!(container)
        dump_sql!(container, output_path, stripped)
        puts "wrote #{output_path} (#{stripped.size} FK(s) stripped for the DR's read-only-subscriber contract)"
      ensure
        stop_container!(container) if container
      end
  
      def docker_available?
        capture3("docker", "--version").last.success?
      end
  
      # The host port Docker assigned (`-p 0:5432`).
      def start_container!(container)
        _out, err, status = capture3(
          # NO --rm. It auto-removes the container the instant it exits, taking its logs with
          # it, so a container that DIED looked exactly like one that was merely slow — which
          # is how a full Docker disk read as "never became ready within 120s". Teardown is
          # already guaranteed by #build!'s `ensure`, which also passes -v for the anonymous
          # data volume. The trade-off: a hard kill before `ensure` leaks a container, which
          # is why they all share one name prefix.
          "docker", "run", "-d",
          "--name", container,
          "-e", "POSTGRES_PASSWORD=#{PASSWORD}",
          "-e", "POSTGRES_DB=#{DBNAME}",
          "-p", "0:5432",
          IMAGE
        )
        fail_build!("db:vanilla:build: failed to start scratch #{IMAGE} container: #{err}") unless status.success?
  
        # One line per bound address (IPv4 and IPv6), same port; take the first.
        port_out, port_err, port_status = capture3("docker", "port", container, "5432/tcp")
        fail_build!("db:vanilla:build: failed to read the assigned port: #{port_err}") unless port_status.success?
        port_out.lines.first.to_s[/:(\d+)\s*\z/, 1].to_i.tap do |port|
          fail_build!("db:vanilla:build: could not parse assigned port from #{port_out.inspect}") if port.zero?
        end
      end
  
      def fail_build!(message)
        raise Error, message
      end
  
      POLL_S = 0.5
      # How long with NO sign of progress before giving up. The question that matters is not
      # "how long has this taken" — on a loaded machine a cold initdb legitimately takes
      # minutes — but "is it still getting anywhere". A wall-clock budget fails a healthy
      # container because the machine is busy, which tells us nothing.
      STALL_S = 90
      # An absolute cap, so a container that logs forever cannot hang a suite.
      MAX_S = 900
      TIMEOUT_ENV = "VANILLA_SCHEMA_READY_MAX_S"
  
      # A REAL QUERY AGAINST POSTGRES_DB, not pg_isready. The image's entrypoint runs a
      # temporary server for initdb, and pg_isready answers on its socket before POSTGRES_DB
      # exists or TCP is listening — so pg_isready would report ready while the very next
      # thing we do still fails.
      #
      # ⛔ AND IT TELLS SLOW FROM DEAD, which the version this replaces did not. That one
      # polled `docker exec` against a container that had already exited, then blamed a 120s
      # timeout. On 2026-11-16 the real cause was `initdb: could not create directory …
      # No space left on device`: the container was gone in under three seconds, and the
      # message sent the investigation to machine load instead of to a full disk.
      def wait_for_ready!(container, db: DBNAME, stall: STALL_S, max: max_ready_s)
        started = now
        last_progress = started
        last_bytes = nil
  
        loop do
          return true if query_ok?(container, db)
  
          state, code = container_state(container)
          unless state == "running"
            fail_build!("db:vanilla:build: scratch #{IMAGE} container #{state || 'disappeared'}" \
                        "#{code ? " (exit #{code})" : ''} after #{(now - started).round(1)}s, " \
                        "before it was ready#{logs_for(container)}")
          end
  
          bytes = log_bytes(container)
          if bytes != last_bytes
            last_bytes = bytes
            last_progress = now
          end
  
          if now - last_progress > stall
            fail_build!("db:vanilla:build: scratch #{IMAGE} container stopped making progress — " \
                        "nothing new for #{stall}s (#{(now - started).round(1)}s in)#{logs_for(container)}")
          end
          if now - started > max
            fail_build!("db:vanilla:build: scratch #{IMAGE} container still not ready after #{max}s " \
                        "(raise #{TIMEOUT_ENV} if this machine is simply slow)#{logs_for(container)}")
          end
  
          sleep POLL_S
        end
      end
  
      def max_ready_s
        Integer(ENV.fetch(TIMEOUT_ENV, MAX_S))
      rescue StandardError
        MAX_S
      end
  
      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  
      def query_ok?(container, db)
        capture3(
          "docker", "exec", container, "psql", "-U", "postgres", "-d", db, "-tAc", "SELECT 1"
        ).last.success?
      end
  
      # ["running"|"exited"|…, exit_code], or [nil, nil] when the container is gone entirely.
      def container_state(container)
        out, _err, status = capture3(
          "docker", "inspect", container, "--format", "{{.State.Status}} {{.State.ExitCode}}"
        )
        return [ nil, nil ] unless status.success?
  
        out.strip.split(/\s+/, 2)
      end
  
      # Progress is the log GROWING. Cheap, and the only signal the image offers while initdb
      # runs.
      def log_bytes(container)
        out, err, status = capture3("docker", "logs", container)
        status.success? ? out.bytesize + err.bytesize : nil
      end
  
      # ⛔ EVERY readiness failure carries the container's own words. Without them the message
      # describes our timer instead of the problem.
      def logs_for(container, tail: 20)
        out, err, status = capture3("docker", "logs", "--tail", tail.to_s, container)
        return " (no logs: the container is already gone)" unless status.success?
  
        body = [ out, err ].reject { |s| s.to_s.strip.empty? }.join("\n").strip
        body.empty? ? " (the container logged nothing)" : ":\n#{body}"
      end
  
      # Replays in a separate `bin/rails runner`, so this process's connection pool never points at a
      # container about to be torn down.
      def replay_schema!(_container, port, vanilla_schema_path)
        script = <<~RUBY
          ActiveRecord::Base.establish_connection(
            adapter: "postgresql", host: "127.0.0.1", port: #{port},
            username: "postgres", password: #{PASSWORD.inspect}, database: #{DBNAME.inspect}
          )
          load(#{vanilla_schema_path.to_s.inspect})
        RUBY
        _out, err, status = capture3(*VanillaSchemaBuilder.replay_command, script)
        fail_build!("db:vanilla:build: schema replay failed:\n#{err}") unless status.success?
      end
  
      # Every foreign key: the DR is a subscriber whose rows were already checked at the source, and
      # vanilla Postgres cannot resolve an FK to a row stored in a descendant table.
      def strip_foreign_keys!(container)
        rows, err, status = capture3(
          "docker", "exec", container,
          "psql", "-U", "postgres", "-d", DBNAME, "-tA", "-F", "\t", "-c",
          "SELECT conrelid::regclass::text, conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE contype = 'f'"
        )
        fail_build!("db:vanilla:build: failed to list FK constraints to strip: #{err}") unless status.success?
  
        rows.split("\n").reject(&:empty?).map { |line| line.split("\t", 3) }.map do |table, name, definition|
          _out, drop_err, drop_status = capture3(
            "docker", "exec", container,
            "psql", "-U", "postgres", "-d", DBNAME, "-c",
            %(ALTER TABLE #{table} DROP CONSTRAINT "#{name}")
          )
          fail_build!("db:vanilla:build: failed to drop FK #{table}.#{name}: #{drop_err}") unless drop_status.success?
          { table: table, name: name, definition: definition }
        end
      end
  
      def dump_sql!(container, output_path, stripped_fks)
        sql, err, status = capture3(
          "docker", "exec", container,
          "pg_dump", "-U", "postgres", "-d", DBNAME,
          "--no-owner", "--no-privileges", "--schema-only"
        )
        fail_build!("db:vanilla:build: pg_dump failed: #{err}") unless status.success?
  
        stripped_note =
          if stripped_fks.empty?
            "-- No FK constraints were present to strip.\n"
          else
            lines = stripped_fks.map { |fk| "--   #{fk[:table]}.#{fk[:name]}: #{fk[:definition]}" }
            <<~NOTE
              -- All #{stripped_fks.size} FK constraint(s) were OMITTED, blanket — the DR is a passive
              -- replication subscriber, never an application-write target, so every row that ever arrives
              -- has already passed FK enforcement at its source. A constraint on the replica adds zero
              -- integrity value and only adds rejection risk (cross-child FK resolution — an FK validating
              -- against an inheritance descendant, not just the literal referenced table — is a ProgreSQL
              -- fork feature vanilla PostgreSQL doesn't have).
              #{lines.join("\n")}
            NOTE
          end
  
        File.write(output_path, <<~HEADER + stripped_note + "--\n" + sql)
          -- GENERATED by `bin/rails db:vanilla:dump && bin/rails db:vanilla:build`.
          -- Do not hand-edit; regenerate instead.
          --
          -- Proven to load cleanly into a scratch postgres:18 (the DR's real version) as part of
          -- generating this file — see ActiveRecord::ProgreSQL::VanillaSchemaBuilder.
          --
        HEADER
      end
  
      # Children run outside this process's bundle, so the replay command resolves its own.
      def capture3(*args, **kwargs)
        return Open3.capture3(*args, **kwargs) unless defined?(Bundler)
  
        Bundler.with_unbundled_env { Open3.capture3(*args, **kwargs) }
      end
  
      # `-v` removes the image's anonymous data volume, which `docker rm -f` otherwise leaks.
      def stop_container!(container)
        capture3("docker", "rm", "-f", "-v", container)
      end
    end
  end
end
