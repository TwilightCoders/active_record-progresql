# frozen_string_literal: true

require 'spec_helper'

# Cross-child foreign keys: a plain `add_foreign_key` to a root whose PK is GLOBAL resolves
# into whatever typed child actually holds the referenced row — no new ActiveRecord DSL.
# The gem contributes no code here; this proves the engine feature works *through* AR
# (and that the introspection fixes don't get in the way — add_foreign_key relies on
# primary_key(:root) resolving to "id", not the bogus ["id","tableoid"] composite).
#
# Partitioning isn't expressible in AR's create_table, so the root + children are raw SQL;
# the foreign key — the gem-relevant surface — goes through the adapter. :progresql-only.
RSpec.describe 'cross-child foreign keys (GLOBAL-referenced root)', :progresql do
  let(:conn) { ActiveRecord::Base.connection }

  before do
    conn.execute('DROP TABLE IF EXISTS ref CASCADE')
    conn.execute('DROP TABLE IF EXISTS node CASCADE')
    conn.execute('CREATE TABLE node (id bigint NOT NULL, kind text NOT NULL) PARTITION BY LIST (kind)')
    conn.execute('ALTER TABLE node ADD PRIMARY KEY (id) GLOBAL')
    conn.execute("CREATE TABLE node_msg PARTITION OF node FOR VALUES IN ('msg')")
    conn.execute("CREATE TABLE node_fct PARTITION OF node FOR VALUES IN ('fct')")
    conn.execute("INSERT INTO node(id, kind) VALUES (1, 'msg'), (3, 'fct')")
    conn.execute('CREATE TABLE ref (id bigint PRIMARY KEY, node_id bigint NOT NULL)')
  end

  after do
    conn.execute('DROP TABLE IF EXISTS ref CASCADE')
    conn.execute('DROP TABLE IF EXISTS node CASCADE')
  end

  it 'AR primary_key resolves to the single user column (not the partseq composite)' do
    expect(conn.primary_key('node')).to eq('id')
  end

  it 'references the GLOBAL key of the root (a plain add_foreign_key, no new DSL)' do
    conn.add_foreign_key(:ref, :node)

    referenced_global = conn.select_value(<<~SQL) == true
      SELECT pg_index_is_global(conindid) FROM pg_constraint
      WHERE conrelid = 'ref'::regclass AND contype = 'f'
    SQL
    expect(referenced_global).to be true
  end

  it 'validates a reference that lives only in a typed child — across different children' do
    conn.add_foreign_key(:ref, :node)

    expect { conn.execute('INSERT INTO ref VALUES (10, 3)') }.not_to raise_error # id=3 only in node_fct
    expect { conn.execute('INSERT INTO ref VALUES (11, 1)') }.not_to raise_error # id=1 only in node_msg
    expect { conn.execute('INSERT INTO ref VALUES (12, 99)') } # in no child
      .to raise_error(ActiveRecord::InvalidForeignKey)
  end

  it 'fires ON DELETE CASCADE when the row is deleted from the typed child, not the root' do
    conn.add_foreign_key(:ref, :node, on_delete: :cascade)
    conn.execute('INSERT INTO ref VALUES (10, 3)')

    conn.execute('DELETE FROM node_fct WHERE id = 3') # delete hits the child directly

    expect(conn.select_value('SELECT count(*) FROM ref WHERE node_id = 3').to_i).to eq(0)
  end
end
