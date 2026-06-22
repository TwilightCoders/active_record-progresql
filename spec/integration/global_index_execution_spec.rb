# frozen_string_literal: true

require 'spec_helper'

# End-to-end against a real ProgreSQL fork: the DDL the adapter emits for `global: true` is
# actually accepted by the engine. The fork enforces "GLOBAL index is only supported on
# partitioned tables", so the spanning index goes on a partitioned root (AR can't yet
# declare PARTITION BY, so the parent is created with raw SQL; the GLOBAL index itself goes
# through the adapter under test). Skipped on vanilla PostgreSQL via the :progresql tag.
#
# Note: these assert *execution + physical existence* via a direct catalog lookup, not AR's
# index_exists?/indexes() — stock AR introspection currently chokes on a fork GLOBAL index
# (its internal partseq discriminator has no column name). Making introspection GLOBAL-aware
# is step 3 (the schema-dump round-trip), pending the maintainer's blessed "is-global"
# predicate. The semantic proof that `global: true` really emits GLOBAL is the plain-table
# rejection below: a LOCAL index would be accepted there.
RSpec.describe 'GLOBAL spanning index execution', :progresql do
  let(:conn) { ActiveRecord::Base.connection }

  before do
    conn.execute('DROP TABLE IF EXISTS spanning_events CASCADE')
    conn.execute(<<~SQL)
      CREATE TABLE spanning_events (
        id     uuid NOT NULL DEFAULT gen_random_uuid(),
        kind   text NOT NULL,
        label  text
      ) PARTITION BY LIST (kind)
    SQL
  end

  after do
    conn.execute('DROP TABLE IF EXISTS spanning_events CASCADE')
  end

  def relation_present?(name)
    conn.select_value("SELECT to_regclass(#{conn.quote(name)}) IS NOT NULL") == true
  end

  it 'creates a GLOBAL unique index on a partitioned root (add_index global: true)' do
    expect { conn.add_index(:spanning_events, :id, unique: true, global: true, name: 'idx_se_id_global') }
      .not_to raise_error

    expect(relation_present?('idx_se_id_global')).to be true
  end

  it 'still creates a plain LOCAL index when global: is omitted' do
    expect { conn.add_index(:spanning_events, :kind, name: 'idx_se_kind_local') }
      .not_to raise_error

    expect(relation_present?('idx_se_kind_local')).to be true
  end

  it 'rejects a GLOBAL index on a non-partitioned table (proves the keyword is really emitted)' do
    conn.execute('DROP TABLE IF EXISTS plain_events CASCADE')
    conn.execute('CREATE TABLE plain_events (id uuid NOT NULL DEFAULT gen_random_uuid())')

    expect { conn.add_index(:plain_events, :id, unique: true, global: true, name: 'idx_pe_id_global') }
      .to raise_error(ActiveRecord::StatementInvalid, /only supported on partitioned tables/)
  ensure
    conn.execute('DROP TABLE IF EXISTS plain_events CASCADE')
  end
end
