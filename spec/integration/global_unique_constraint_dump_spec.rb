# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

# A GLOBAL UNIQUE constraint (`ALTER TABLE ... ADD CONSTRAINT ... UNIQUE (id) GLOBAL`), as Loma's
# entity_id_global and source_id_global are. Stock ActiveRecord dumps it from pg_constraint.conkey,
# which on a GLOBAL constraint carries the internal partseq discriminator (tableoid), and has no
# notion of GLOBAL: it came out as `t.unique_constraint ["id", "tableoid"]`, which reloads as a
# LOCAL constraint over a system column. It must survive dump -> load as a GLOBAL constraint.
RSpec.describe 'schema dump of a GLOBAL unique constraint', :progresql do
  let(:conn) { ActiveRecord::Base.connection }

  before do
    conn.execute(<<~SQL)
      DROP TABLE IF EXISTS gu_root CASCADE;
      CREATE TABLE gu_root (id uuid NOT NULL, name text);
      CREATE TABLE gu_child () INHERITS (gu_root);
      ALTER TABLE gu_root ADD CONSTRAINT gu_root_id_global UNIQUE (id) GLOBAL;
    SQL
  end

  after { conn.execute('DROP TABLE IF EXISTS gu_root CASCADE') }

  def dump_table(name)
    io = StringIO.new
    conn.create_schema_dumper({}).send(:table, name.to_s, io)
    io.string
  end

  def constraint(name)
    conn.select_one(<<~SQL)
      SELECT c.contype, pg_get_constraintdef(c.oid) AS def, coalesce(pg_index_is_global(c.conindid), false) AS global
        FROM pg_constraint c WHERE c.conname = #{conn.quote(name)}
    SQL
  end

  it 'dumps the user columns with global: true, never the discriminator' do
    dump = dump_table(:gu_root)
    expect(dump).to include('t.unique_constraint ["id"], name: "gu_root_id_global", global: true')
    expect(dump).not_to include('tableoid')
  end

  it 'reloads as a GLOBAL unique constraint, and dumps the same again' do
    dump = dump_table(:gu_root)
    conn.execute('DROP TABLE gu_root CASCADE')
    conn.instance_eval(dump)

    expect(constraint('gu_root_id_global')).to include('contype' => 'u', 'def' => 'UNIQUE (id) GLOBAL', 'global' => true)
    expect(dump_table(:gu_root)).to eq(dump)
  end

  it 'adds one through add_unique_constraint with global: true' do
    conn.execute('ALTER TABLE gu_root DROP CONSTRAINT gu_root_id_global')
    conn.add_unique_constraint(:gu_root, :id, name: 'gu_root_id_global', global: true)
    expect(constraint('gu_root_id_global')).to include('def' => 'UNIQUE (id) GLOBAL', 'global' => true)
  end

  it 'leaves a LOCAL unique constraint as stock ActiveRecord dumps it' do
    conn.execute('ALTER TABLE gu_root ADD CONSTRAINT gu_root_name_local UNIQUE (name)')
    expect(dump_table(:gu_root)).to include("t.unique_constraint [\"name\"], name: \"gu_root_name_local\"\n")
  end

  it 'drops global: in a vanilla dump' do
    dump = ActiveRecord::ProgreSQL::VanillaDump.enable! { dump_table(:gu_root) }
    expect(dump).to include("t.unique_constraint [\"id\"], name: \"gu_root_id_global\"\n")
  end
end
