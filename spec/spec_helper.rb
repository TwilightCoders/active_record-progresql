require 'active_record'
require 'active_record/progresql'
require 'pry'

# active_record-mti owns the `inherits:` DSL; this gem composes with it but doesn't depend on
# it. MTI wires via a Rails railtie, so with no Rails here its prepends are applied manually —
# shared by every spec that needs a real inheritance hierarchy (not just the composition spec
# itself), so each doesn't reinvent this guard. `Module#prepend` is idempotent (re-prepending
# an already-prepended module is a no-op), so requiring this from multiple spec files is safe
# regardless of RSpec's randomized run order.
ARPG_MTI_LOADED =
  begin
    require 'active_record/mti'
    require 'active_record/mti/core_extension'
    require 'active_record/mti/connection_adapters/postgresql/schema_statements'
    require 'active_record/mti/connection_adapters/postgresql/adapter'
    require 'active_record/mti/schema_dumper'
    ca = ActiveRecord::ConnectionAdapters
    ActiveRecord::Base.prepend(ActiveRecord::MTI::CoreExtension)
    ca::PostgreSQLAdapter.prepend(ActiveRecord::MTI::ConnectionAdapters::PostgreSQL::Adapter)
    ca::PostgreSQLAdapter.prepend(ActiveRecord::MTI::ConnectionAdapters::PostgreSQL::SchemaStatements)
    ActiveRecord::SchemaDumper.prepend(ActiveRecord::MTI::SchemaDumper)
    true
  rescue LoadError
    false
  end

# A live PostgreSQL connection used by DDL-generation specs (tagged `:db`). The GLOBAL
# keyword is fork-only, but *emitting* the DDL string is not — the visitor only probes the
# server version for feature support, so vanilla PostgreSQL is enough to assert generation.
# (Executing GLOBAL DDL / round-trip specs need a real ProgreSQL build; those are separate.)
module PGTestConnection
  CONFIG = {
    adapter: 'postgresql',
    host: ENV.fetch('PGHOST', 'localhost'),
    port: Integer(ENV.fetch('PGPORT', 5432)),
    database: ENV.fetch('PGDATABASE', 'active_record_progresql_test'),
    username: ENV['PGUSER'],
    password: ENV['PGPASSWORD']
  }.compact.freeze

  # CI sets ARPG_REQUIRE_PROGRESQL=1: a run that cannot reach a ProgreSQL server then FAILS
  # instead of skipping, because a green run in which every database spec skipped tested nothing.
  def self.required? = ENV['ARPG_REQUIRE_PROGRESQL'] == '1'

  def self.unusable!(example, why)
    raise why if required?

    example.skip(why)
  end

  def self.available?
    return @available if defined?(@available)

    ActiveRecord::Base.establish_connection(CONFIG)
    ActiveRecord::Base.connection.execute('SELECT 1')
    @available = true
  rescue StandardError => e
    warn "[spec] PostgreSQL unavailable — :db specs will be skipped (#{e.class}: #{e.message})"
    @available = false
  end
end

RSpec.configure do |config|
  config.order = 'random'
  config.filter_run_when_matching :focus
  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end
  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end
  config.shared_context_metadata_behavior = :apply_to_host_groups

  config.before(:each, :db) do
    PGTestConnection.unusable!(self, 'PostgreSQL connection unavailable') unless PGTestConnection.available?
  end

  # `:progresql` specs execute fork-only DDL (GLOBAL spanning indexes), so they need a
  # real ProgreSQL build, not vanilla PostgreSQL. Skipped otherwise. Point the suite at a
  # fork cluster via PGHOST/PGPORT/PGDATABASE to run them.
  config.before(:each, :progresql) do
    PGTestConnection.unusable!(self, 'PostgreSQL connection unavailable') unless PGTestConnection.available?
    unless ActiveRecord::Base.connection.progresql?
      PGTestConnection.unusable!(self, 'requires a ProgreSQL fork build (vanilla PostgreSQL connected)')
    end
  end
end
