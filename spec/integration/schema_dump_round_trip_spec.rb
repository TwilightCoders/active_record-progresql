# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

# The load-bearing feature: a spanning ProgreSQL schema survives `db:schema:dump`, so
# schema.rb stays canonical (no forced fallback to structure.sql). Proven against a real
# fork: dump emits `global: true`, reloading that dump reproduces real GLOBAL indexes
# (pg_index_is_global), and a second dump is byte-identical to the first. :progresql-only.
RSpec.describe 'schema dump round-trip for GLOBAL spanning schema', :progresql do
  let(:conn) { ActiveRecord::Base.connection }

  before do
    conn.drop_table(:widgets, if_exists: true)
    conn.create_table(:widgets, id: :uuid, global: true) do |t|
      t.uuid :tenant
      t.string :name
    end
    conn.add_index(:widgets, :tenant, unique: true, global: true, name: 'idx_widgets_tenant_g')
    conn.add_index(:widgets, :name, name: 'idx_widgets_name')
  end

  after { conn.drop_table(:widgets, if_exists: true) }

  def dump_table(name)
    io = StringIO.new
    conn.create_schema_dumper({}).send(:table, name.to_s, io)
    io.string
  end

  def really_global?(index_name)
    conn.select_value("SELECT coalesce(pg_index_is_global(#{conn.quote(index_name)}::regclass), false)") == true
  end

  it 'emits global: true on the create_table line and the spanning index' do
    dump = dump_table(:widgets)

    expect(dump).to match(/create_table "widgets",.*\bglobal: true\b.*do \|t\|/)
    expect(dump).to match(/t\.index \["tenant"\].*unique: true, global: true/)
    expect(dump).to match(/t\.index \["name"\], name: "idx_widgets_name"\n/) # local: no global
    expect(dump).not_to include('"tableoid"')                                # discriminator not leaked
  end

  it 'reloads the dump into real GLOBAL indexes (pg_index_is_global)' do
    dump = dump_table(:widgets)

    conn.drop_table(:widgets, if_exists: true)
    conn.instance_eval(dump) # the dump is create_table … do |t| … end against the connection

    expect(really_global?('widgets_pkey')).to be true
    expect(really_global?('idx_widgets_tenant_g')).to be true
    expect(really_global?('idx_widgets_name')).to be false
  end

  it 'is stable: dump -> load -> dump reproduces the same schema' do
    dump1 = dump_table(:widgets)

    conn.drop_table(:widgets, if_exists: true)
    conn.instance_eval(dump1)
    dump2 = dump_table(:widgets)

    expect(dump2).to eq(dump1)
  end
end
