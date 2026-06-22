# frozen_string_literal: true

require 'spec_helper'

# The read side of the schema-dump round-trip: against a real ProgreSQL build, the adapter
# must introspect GLOBAL indexes without crashing, recover their user-facing columns (the
# fork pads a GLOBAL index key with an internal partseq discriminator), and flag `global`
# via the blessed pg_index_is_global() predicate. Stock AR #indexes() crashes here; this
# proves the override fixes it. Skipped on vanilla PostgreSQL via :progresql.
RSpec.describe 'GLOBAL index introspection', :progresql do
  let(:conn) { ActiveRecord::Base.connection }

  before do
    conn.drop_table(:facts, if_exists: true)
    conn.create_table(:facts, id: :uuid, global: true)
    conn.execute('ALTER TABLE facts ADD COLUMN tenant uuid, ADD COLUMN deleted_at timestamptz, ADD COLUMN name text')
    conn.add_index(:facts, :tenant, unique: true, global: true, name: 'idx_facts_tenant_global')
    conn.add_index(:facts, :name, name: 'idx_facts_name_local')
    conn.add_index(:facts, :deleted_at, where: 'deleted_at IS NOT NULL', name: 'idx_facts_partial')
  end

  after { conn.drop_table(:facts, if_exists: true) }

  def index(name)
    conn.indexes(:facts).find { |i| i.name == name }
  end

  it 'introspects without raising (stock AR crashes on the partseq-padded key)' do
    expect { conn.indexes(:facts) }.not_to raise_error
  end

  it 'flags a GLOBAL index and recovers its real columns (partseq discriminator dropped)' do
    idx = index('idx_facts_tenant_global')
    expect(idx.global?).to be true
    expect(idx.unique).to be true
    expect(idx.columns).to eq(['tenant'])
  end

  it 'leaves a plain index LOCAL' do
    idx = index('idx_facts_name_local')
    expect(idx.global?).to be false
    expect(idx.columns).to eq(['name'])
  end

  it 'still parses a partial index correctly alongside GLOBAL (WHERE not swallowed)' do
    idx = index('idx_facts_partial')
    expect(idx.global?).to be false
    expect(idx.where).to include('deleted_at IS NOT NULL')
  end
end
