# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

# The engine mirrors an FK referencing a GLOBAL-indexed root onto every MTI child of that
# root (see cross_child_foreign_key_spec.rb — pg_constraint.conparentid links the mirror
# back to the original). Rails' stock SchemaDumper#foreign_keys has no notion of this: it
# just enumerates every pg_constraint row with contype='f' on the table, so a schema dump
# re-declares BOTH the canonical FK and its engine-generated mirror as independent
# `add_foreign_key` lines with the SAME resulting name — replaying that dump against an
# empty database aborts with PG::DuplicateObject the moment the second (mirror) line runs,
# because the first line's `add_foreign_key` already recreated the mirror as a side effect.
#
# Reproduces the exact failure mode found in claudepilot's db/schema.rb (fk_ai_identity /
# fk_ai_identity_1 on the `ai` table, referencing entity/identity) at gem-scope, with a
# minimal 3-table fixture: data (GLOBAL root) -> entity (MTI child) <- referrer (the FK).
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
  end unless defined?(ARPG_MTI_LOADED)

RSpec.describe 'schema dump of an FK referencing a GLOBAL MTI root', :progresql do
  let(:conn) { ActiveRecord::Base.connection }

  before do
    skip 'active_record-mti not available' unless ARPG_MTI_LOADED
    conn.execute('DROP TABLE IF EXISTS referrer CASCADE')
    conn.execute('DROP TABLE IF EXISTS entity CASCADE')
    conn.execute('DROP TABLE IF EXISTS data CASCADE')

    conn.create_table(:data, id: :uuid, global: true) { |t| t.string :name }
    conn.create_table(:entity, inherits: :data) { |t| t.string :kind }
    conn.create_table(:referrer, id: :uuid) { |t| t.uuid :data_id }
    conn.add_foreign_key(:referrer, :data, column: :data_id, name: 'fk_referrer_data')
  end

  after do
    next unless ARPG_MTI_LOADED

    conn.execute('DROP TABLE IF EXISTS referrer CASCADE')
    conn.execute('DROP TABLE IF EXISTS entity CASCADE')
    conn.execute('DROP TABLE IF EXISTS data CASCADE')
  end

  def dump_table(name)
    io = StringIO.new
    conn.create_schema_dumper({}).send(:table, name.to_s, io)
    io.string
  end

  # add_foreign_key lines are emitted by the dumper's separate #foreign_keys(table, stream)
  # step (called once per table during the full #dump, after every create_table block) —
  # NOT by #table itself. Exercise that exact method, the one the real schema.rb dump uses.
  def dump_foreign_keys(name)
    io = StringIO.new
    conn.create_schema_dumper({}).send(:foreign_keys, name.to_s, io)
    io.string
  end

  it 'the engine really did mirror the FK onto the MTI child (sanity check on the premise)' do
    mirrors = conn.select_value(<<~SQL).to_i
      SELECT count(*) FROM pg_constraint
      WHERE conrelid = 'referrer'::regclass AND contype = 'f' AND conparentid <> 0
    SQL
    expect(mirrors).to eq(1)
  end

  it 'connection#foreign_keys does not surface the engine-mirrored constraint' do
    names = conn.foreign_keys(:referrer).map(&:name)
    expect(names).to eq(['fk_referrer_data'])
  end

  it 'dumps only the canonical add_foreign_key line, not the mirror' do
    dump = dump_foreign_keys(:referrer)
    add_fk_lines = dump.lines.grep(/add_foreign_key/)
    expect(add_fk_lines.size).to eq(1)
    expect(dump).to include('add_foreign_key "referrer", "data"')
  end

  it 'replaying every dumped add_foreign_key line in sequence against a fresh copy does not raise ' \
     '(the exact failure mode: db/schema.rb aborting PG::DuplicateObject on a fresh db:schema:load)' do
    dump = dump_foreign_keys(:referrer)
    add_fk_lines = dump.lines.grep(/add_foreign_key/)

    # Only the canonical FK is directly droppable — like the entity_type CHECK constraint
    # case, the engine-mirrored copy is not (conislocal=false); removing the canonical one
    # cascades the mirror away too, leaving a truly-empty slate to replay onto.
    conn.remove_foreign_key(:referrer, name: 'fk_referrer_data')
    expect { add_fk_lines.each { |line| conn.instance_eval(line) } }.not_to raise_error
  end
end
