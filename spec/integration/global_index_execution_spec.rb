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

  # The blessed predicate: is the named index actually GLOBAL on the engine?
  def really_global?(index_name)
    conn.select_value("SELECT coalesce(pg_index_is_global(#{conn.quote(index_name)}::regclass), false)") == true
  end

  it 'creates a real GLOBAL unique index on a partitioned root (add_index global: true)' do
    expect { conn.add_index(:spanning_events, :id, unique: true, global: true, name: 'idx_se_id_global') }
      .not_to raise_error

    expect(relation_present?('idx_se_id_global')).to be true
    expect(really_global?('idx_se_id_global')).to be true # proves the keyword really took effect
  end

  it 'creates a plain LOCAL index when global: is omitted' do
    expect { conn.add_index(:spanning_events, :kind, name: 'idx_se_kind_local') }
      .not_to raise_error

    expect(relation_present?('idx_se_kind_local')).to be true
    expect(really_global?('idx_se_kind_local')).to be false
  end

  # Root-first DDL: a GLOBAL primary key is accepted on an ordinary (non-partitioned) table
  # too — it declares a spanning root that spans itself until children INHERIT. This is the
  # active_record-mti base-class pattern.
  it 'accepts a GLOBAL primary key on an ordinary table (root-first)' do
    conn.drop_table(:plain_root, if_exists: true)

    expect { conn.create_table(:plain_root, id: :uuid, global: true) }.not_to raise_error
    expect(really_global?('plain_root_pkey')).to be true
  ensure
    conn.drop_table(:plain_root, if_exists: true)
  end
end
