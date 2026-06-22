# frozen_string_literal: true

require 'spec_helper'

# Step 1 of the build: `global:` on the index path (add_index / t.index) emits the
# ProgreSQL GLOBAL keyword. These assert the generated DDL *string* — the visitor only
# probes the server version for feature support, so vanilla PostgreSQL suffices; the
# fork-only DDL is never executed here. Later steps (global PK on create_table, the
# schema-dump round-trip, cross-child FKs) stay pending below.
RSpec.describe 'ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::SchemaStatements (DSL)', :db do
  let(:conn) { ActiveRecord::Base.connection }

  # Build the CREATE INDEX DDL without executing it.
  def index_ddl(table, columns, **options)
    create_index = conn.build_create_index_definition(table, columns, **options)
    conn.send(:schema_creation).accept(create_index)
  end

  # Build the CREATE TABLE DDL without executing it.
  def table_ddl(table, **options, &block)
    td = conn.send(:build_create_table_definition, table, **options, &block)
    conn.send(:schema_creation).accept(td)
  end

  describe 'global: true on add_index' do
    it 'emits CREATE UNIQUE INDEX ... GLOBAL (GLOBAL is the final token)' do
      sql = index_ddl(:entity, :id, unique: true, global: true)

      expect(sql).to start_with('CREATE UNIQUE INDEX')
      expect(sql).to include('"entity"')
      expect(sql).to include('"id"')
      expect(sql).to end_with(' GLOBAL')
    end

    it 'appends GLOBAL to a non-unique index too' do
      sql = index_ddl(:data, :tenant_id, global: true)

      expect(sql).to start_with('CREATE INDEX')
      expect(sql).not_to include('UNIQUE')
      expect(sql).to end_with(' GLOBAL')
    end

    it 'carries the flag onto the IndexDefinition (the dumper reads this back)' do
      index = conn.build_create_index_definition(:entity, :id, unique: true, global: true).index
      expect(index.global?).to be true
    end
  end

  describe 'global: omitted (default LOCAL)' do
    it 'leaves a unique index unchanged — no GLOBAL keyword' do
      sql = index_ddl(:entity, :id, unique: true)

      expect(sql).to start_with('CREATE UNIQUE INDEX')
      expect(sql).not_to include('GLOBAL')
    end

    it 'reports #global? false on the IndexDefinition' do
      index = conn.build_create_index_definition(:entity, :id, unique: true).index
      expect(index.global?).to be false
    end
  end

  describe 'schema dump round-trip' do
    it 're-emits global: true so schema.rb is not lossy' do
      pending 'schema_dumper: round-trip GLOBAL'
      # load golden schema -> dump -> reload -> spanning indexes identical
      raise 'not implemented'
    end
  end

  describe 'global primary key on create_table' do
    it 'emits a table-level PRIMARY KEY (id) GLOBAL — not an inline column PK' do
      sql = table_ddl(:data, id: :uuid, global: true)

      expect(sql).to include('PRIMARY KEY ("id") GLOBAL')
      # the id column itself is plain (typed, NOT NULL) — the PK moved to a table constraint
      expect(sql).to match(/"id" uuid.*NOT NULL/)
      expect(sql.scan('PRIMARY KEY').size).to eq(1)
    end

    it 'preserves the uuid default when promoting to a GLOBAL primary key' do
      sql = table_ddl(:data, id: :uuid, global: true)
      expect(sql).to include('DEFAULT gen_random_uuid()')
    end

    it 'leaves a normal primary key untouched when global: is omitted (inline, LOCAL)' do
      sql = table_ddl(:data, id: :uuid)

      expect(sql).not_to include('GLOBAL')
      expect(sql).to match(/"id" uuid.*PRIMARY KEY/) # inline PK, unchanged
    end
  end

  describe 'cross-child foreign keys' do
    it 'a FK to an inheritance root resolves into a typed child (engine-side; no new DSL)' do
      pending 'integration: cross-child FK via GLOBAL referenced index (requires ProgreSQL)'
      raise 'not implemented'
    end
  end
end
