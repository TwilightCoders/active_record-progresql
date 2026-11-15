# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

# active_record-progresql is designed to compose with active_record-mti: MTI owns the
# `inherits:` DSL (the inheritance hierarchy); this gem adds the GLOBAL spanning primitives
# over it. This proves the two coexist on a real fork — both adapters prepend onto the same
# PostgreSQL internals, and both DSLs must survive a schema dump.
#
# MTI wires via a Rails railtie; with no Rails here we apply its prepends manually. Guarded:
# the whole group skips if active_record-mti isn't loadable (e.g. CI without the sibling).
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

RSpec.describe 'composition with active_record-mti', :progresql do
  let(:conn) { ActiveRecord::Base.connection }

  before do
    skip 'active_record-mti not available' unless ARPG_MTI_LOADED
    conn.execute('DROP TABLE IF EXISTS entity CASCADE')
    conn.execute('DROP TABLE IF EXISTS data CASCADE')
  end

  after do
    next unless ARPG_MTI_LOADED

    conn.execute('DROP TABLE IF EXISTS entity CASCADE')
    conn.execute('DROP TABLE IF EXISTS data CASCADE')
  end

  def dump(*tables)
    io = StringIO.new
    dumper = conn.create_schema_dumper({})
    tables.each { |t| dumper.send(:table, t.to_s, io) }
    io.string
  end

  it 'creates an MTI child of a GLOBAL-PK root: spanning root, LOCAL leaf' do
    conn.create_table(:data, id: :uuid, global: true) { |t| t.string :name }
    conn.create_table(:entity, inherits: :data) { |t| t.string :kind }

    # root carries the GLOBAL spanning PK
    expect(conn.send(:primary_key_global?, :data)).to be true
    # child inherits the columns and gets a LOCAL primary key (the spanning-placement rule:
    # leaf id is auto-satisfied by the root GLOBAL PK)
    expect(conn.columns(:entity).map(&:name)).to include('id', 'name', 'kind')
    expect(conn.primary_key(:entity)).to eq('id')
    expect(conn.send(:primary_key_global?, :entity)).to be false
  end

  it 'dumps both DSLs: global: on the root, inherits: on the child' do
    conn.create_table(:data, id: :uuid, global: true) { |t| t.string :name }
    conn.create_table(:entity, inherits: :data) { |t| t.string :kind }

    schema = dump(:data, :entity)

    expect(schema).to match(/create_table "data",.*\bglobal: true\b.*do \|t\|/)
    expect(schema).to match(/create_table "entity",.*inherits: ['"]data['"]/)
    # MTI strips inherited columns from the child; only entity's own column remains
    expect(schema).to match(/create_table "entity".*do \|t\|\s*\n\s*t\.string "kind"\s*\n\s*end/m)
  end

  # active_record-mti's #inherit_indexes copies a parent's non-PK indexes to the child. With
  # the spanning model, a LOCAL index must be copied (INHERITS doesn't propagate it), but a
  # GLOBAL index must NOT — it already spans the children. MTI skips global indexes via the
  # `global?` reader this gem adds to IndexDefinition.
  it 'copies a LOCAL index from the root to the child but skips the GLOBAL (spanning) one' do
    conn.create_table(:data, id: :uuid, global: true) do |t|
      t.string :name
      t.uuid :tenant
    end
    conn.add_index(:data, :name, name: 'idx_data_name_local')
    conn.add_index(:data, :tenant, unique: true, global: true, name: 'idx_data_tenant_g')

    conn.create_table(:entity, inherits: :data) { |t| t.string :kind }

    child = conn.indexes(:entity)
    expect(child.map(&:columns)).to include(['name'])   # LOCAL index inherited
    expect(child.map(&:columns)).not_to include(['tenant']) # GLOBAL spanning index NOT copied
    expect(child.none?(&:global?)).to be true
  end
end
