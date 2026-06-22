# frozen_string_literal: true

require 'rails/railtie'

module ActiveRecord
  module ProgreSQL
    # Wires progresql's adapter extensions into ActiveRecord's PostgreSQL adapter once
    # AR is loaded. Mirrors active_record-mti's railtie integration.
    class Railtie < Rails::Railtie
      initializer 'active_record-progresql.extend_postgresql_adapter' do
        ActiveSupport.on_load(:active_record) do
          require 'active_record/progresql/connection_adapters/postgresql/schema_statements'
          require 'active_record/progresql/connection_adapters/postgresql/schema_dumper'

          # TODO(agent): prepend the extension modules onto the live adapter + dumper:
          #   ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.prepend(
          #     ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::SchemaStatements)
          #   ActiveRecord::ConnectionAdapters::PostgreSQL::SchemaDumper.prepend(
          #     ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::SchemaDumper)
          # Match the exact AR version's seam — see active_record-mti's railtie.
        end
      end
    end
  end
end
