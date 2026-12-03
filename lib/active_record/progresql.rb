# frozen_string_literal: true

require_relative 'progresql/version'

require 'active_support/inflector'
require 'active_support/lazy_load_hooks'

# Register ProgreSQL as an inflection acronym — exactly as Rails does for PostgreSQL — so
# the name inflects correctly everywhere: "progresql".camelize => "ProgreSQL",
# "ProgreSQL".underscore => "progresql" (autoloading, generators, adapter-name resolution).
ActiveSupport::Inflector.inflections(:en) do |inflect|
  inflect.acronym 'ProgreSQL'
end

module ActiveRecord
  # active_record-progresql — extends ActiveRecord's PostgreSQL adapter to *express* and
  # *round-trip* ProgreSQL fork features, so schema.rb stays canonical for a ProgreSQL DB:
  #
  #   • GLOBAL spanning indexes — true cross-partition / cross-inheritance-child
  #     PRIMARY KEY / UNIQUE (vanilla PG only enforces per-table / forces the partition
  #     key into the constraint).
  #
  #   • cross-child foreign keys — a FK to an inheritance/partition root that resolves
  #     into any typed child (vanilla PG FKs apply to a single table only, both sides).
  #
  # Composes with active_record-mti (which owns the `inherits:` DSL): MTI provides the
  # hierarchy; progresql adds the `global:` option on index/PK/unique declarations and —
  # the load-bearing piece — the schema-dumper round-trip, so the fork features survive
  # `db:schema:dump` (no forced fallback to schema_format = :sql).
  #
  # Golden fixture the DSL must reproduce: claudepilot db/structure.sql
  # (23 tables / 101 FKs / 3 spanning indexes, progresql-validated).
  module ProgreSQL
    class Error < StandardError; end
  end
end

require_relative 'progresql/vanilla_dump'
require_relative 'progresql/index_integrity'
require_relative 'progresql/global_index_rebuild'
require_relative 'progresql/vanilla_schema_builder'
require_relative 'progresql/connection_adapters/index_definition'
require_relative 'progresql/connection_adapters/primary_key_definition'
require_relative 'progresql/connection_adapters/postgresql/detection'
require_relative 'progresql/connection_adapters/postgresql/schema_statements'
require_relative 'progresql/connection_adapters/postgresql/schema_dumper'
require_relative 'progresql/connection_adapters/postgresql/schema_creation'
require_relative 'progresql/connection_adapters/postgresql/table_definition'

# Wire the adapter extensions onto AR's live PostgreSQL adapter. Done via the
# :active_record load hook (not the Railtie) so the gem works with plain ActiveRecord
# too — no Rails required. The Railtie still loads under Rails but defers to this.
ActiveSupport.on_load(:active_record) do
  require 'active_record/connection_adapters/postgresql_adapter'

  ActiveRecord::ConnectionAdapters::IndexDefinition
    .include(ActiveRecord::ProgreSQL::ConnectionAdapters::IndexDefinition)
  ActiveRecord::ConnectionAdapters::PrimaryKeyDefinition
    .include(ActiveRecord::ProgreSQL::ConnectionAdapters::PrimaryKeyDefinition)
  ActiveRecord::ConnectionAdapters::PostgreSQLAdapter
    .include(ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::Detection)
  ActiveRecord::ConnectionAdapters::PostgreSQLAdapter
    .prepend(ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::SchemaStatements)
  ActiveRecord::ConnectionAdapters::PostgreSQL::SchemaCreation
    .prepend(ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::SchemaCreation)
  ActiveRecord::ConnectionAdapters::PostgreSQL::TableDefinition
    .prepend(ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::TableDefinition)
  ActiveRecord::SchemaDumper
    .prepend(ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::SchemaDumper)
  ActiveRecord::ConnectionAdapters::PostgreSQL::SchemaDumper
    .prepend(ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::SchemaDumper::UniqueConstraints)
end

# ActiveRecord::Mesh dialect — registered only when the mesh gem is loaded, so neither gem
# depends on the other. Must come after VanillaDump and Detection are defined.
require_relative 'progresql/mesh_dialect' if defined?(ActiveRecord::Mesh::Dialect)
require_relative 'progresql/mesh_index_integrity' if defined?(ActiveRecord::Mesh::PeerDirectory)

require_relative 'progresql/railtie' if defined?(Rails::Railtie)
