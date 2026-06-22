# frozen_string_literal: true

require 'spec_helper'

# TDD seeds for the `global:` spanning-index DSL. Pending until the adapter extension is
# implemented — they pin the target behavior the dedicated agent builds to. Run against a
# live ProgreSQL build (>= progresql-c1 root-first-GLOBAL fix).
RSpec.describe 'ActiveRecord::Progresql::ConnectionAdapters::PostgreSQL::SchemaStatements (DSL)' do
  describe 'global: option on indexes' do
    it 'emits a GLOBAL primary key on create_table' do
      pending 'schema_statements: global primary key'
      # create_table(:data, id: :uuid, primary_key: { global: true })
      # expect(ddl_for(:data)).to include('PRIMARY KEY (id) GLOBAL')
      raise 'not implemented'
    end

    it 'emits UNIQUE (id) GLOBAL for add_index unique:, global: true on a sub-root' do
      pending 'schema_statements: global unique index'
      # add_index(:entity, :id, unique: true, global: true)
      raise 'not implemented'
    end

    it 'leaves a LOCAL unique index unchanged when global: is omitted' do
      pending 'schema_statements: local default'
      raise 'not implemented'
    end
  end

  describe 'schema dump round-trip' do
    it 're-emits global: true so schema.rb is not lossy' do
      pending 'schema_dumper: round-trip GLOBAL'
      # load golden schema -> dump -> reload -> spanning indexes identical
      raise 'not implemented'
    end
  end

  describe 'cross-child foreign keys' do
    it 'a FK to an inheritance root resolves into a typed child (engine-side; no new DSL)' do
      pending 'integration: cross-child FK via GLOBAL referenced index'
      raise 'not implemented'
    end
  end
end
