# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

# #22: VanillaDump mode strips the fork-only GLOBAL keyword from a schema dump so it's
# loadable on stock PostgreSQL.
#
# Turns out that's *sufficient* on its own for the normal case: active_record-mti's own
# `create_table` override (`inherit_indexes`) already runs `ALTER TABLE ... ADD PRIMARY KEY
# (id)` on every inherited child, unconditionally — independent of GLOBAL entirely. Replaying
# a vanilla-mode dump THROUGH create_table (not loading it as raw SQL text) reproduces that
# side effect automatically, so every table ends up with its own real local id-uniqueness with
# no extra DSL needed. Verified directly against claudepilot's real dev DB: all 21
# MTI-descendant tables already carry a real local PK (`conn.primary_keys(table)` non-empty),
# app-node side, GLOBAL or not.
#
# VanillaDump ALSO carries a synthesis safety net (`synthesize_id_index?`) for a table that
# genuinely has no local id-uniqueness of its own — which is exactly how the real DR ended up
# in this state: it was bootstrapped some other way (not by replaying create_table through
# ActiveRecord), so it never got MTI's automatic PK. That path is tested below by explicitly
# dropping the auto-added PK to reconstruct the DR's actual condition, rather than assuming
# it — a normal `inherits:` table doesn't naturally reach it.
RSpec.describe 'vanilla schema dump (VanillaDump)', :progresql do
  let(:conn) { ActiveRecord::Base.connection }

  before do
    skip 'active_record-mti not available' unless ARPG_MTI_LOADED
    conn.drop_table(:vd_leaf, if_exists: true)
    conn.drop_table(:vd_subroot, if_exists: true)
    conn.drop_table(:vd_root, if_exists: true)

    conn.create_table(:vd_root, id: :uuid, global: true) { |t| t.string :name }
    conn.create_table(:vd_subroot, inherits: 'vd_root') { |t| t.string :kind }
    conn.add_index(:vd_subroot, :id, unique: true, global: true, name: 'vd_subroot_id_uniq')
    conn.create_table(:vd_leaf, inherits: 'vd_subroot') { |t| t.text :body }
  end

  after do
    conn.drop_table(:vd_leaf, if_exists: true)
    conn.drop_table(:vd_subroot, if_exists: true)
    conn.drop_table(:vd_root, if_exists: true)
  end

  def dump_table(name)
    io = StringIO.new
    conn.create_schema_dumper({}).send(:table, name.to_s, io)
    io.string
  end

  def vanilla_dump_table(name)
    dump = nil
    ActiveRecord::ProgreSQL::VanillaDump.enable! { dump = dump_table(name) }
    dump
  end

  describe 'the root (owns the spanning GLOBAL PRIMARY KEY)' do
    it 'strips global: true from create_table but keeps a plain PRIMARY KEY on id' do
      dump = vanilla_dump_table(:vd_root)

      expect(dump).not_to match(/\bglobal: true\b/)
      expect(dump).to match(/create_table "vd_root", id: :uuid,.*force: :cascade do \|t\|/)
    end

    it 'does not affect the default (non-vanilla) dump' do
      dump = dump_table(:vd_root)
      expect(dump).to match(/\bglobal: true\b/)
    end
  end

  describe 'the sub-root (owns its own GLOBAL unique index, ALSO has a real local PK via MTI)' do
    it 'has its own local PK already, from active_record-mti — not from GLOBAL at all' do
      expect(conn.primary_keys('vd_subroot')).to eq([ 'id' ])
    end

    it 'strips global: true from its own index but keeps the index itself' do
      dump = vanilla_dump_table(:vd_subroot)

      expect(dump).not_to match(/\bglobal: true\b/)
      expect(dump).to match(/t\.index \["id"\], name: "vd_subroot_id_uniq", unique: true\n/)
    end
  end

  describe 'an ordinary inherited leaf (no GLOBAL of its own)' do
    it 'already has its own real local PK via active_record-mti — GLOBAL never covered it' do
      expect(conn.primary_keys('vd_leaf')).to eq([ 'id' ])
    end

    it 'needs no synthesis: create_table replay already gives it a local PK' do
      expect(ActiveRecord::ProgreSQL::VanillaDump.synthesize_id_index?('vd_leaf', conn)).to be(false)
    end

    it 'the vanilla dump has no GLOBAL syntax and no synthesized index (none needed)' do
      dump = vanilla_dump_table(:vd_leaf)
      expect(dump).not_to match(/\bglobal: true\b/)
      expect(dump).not_to include('vd_leaf_id_key')
    end
  end

  describe 'a table with genuinely NO local id-uniqueness (reconstructs how the real DR ended up this way)' do
    before do
      # The DR's actual condition: its schema was never built by replaying create_table
      # through ActiveRecord (which is what adds this PK automatically) — reproduced here by
      # removing the auto-added PK after the fact, the only way to reach this state normally.
      conn.execute('ALTER TABLE vd_leaf DROP CONSTRAINT vd_leaf_pkey')
    end

    it 'has no local PK or unique index of its own' do
      expect(conn.primary_keys('vd_leaf')).to eq([])
      expect(conn.indexes('vd_leaf')).to be_empty
    end

    it 'synthesize_id_index? correctly identifies it as needing one, via the GLOBAL-covered ancestor chain' do
      expect(ActiveRecord::ProgreSQL::VanillaDump.synthesize_id_index?('vd_leaf', conn)).to be(true)
    end

    it 'the vanilla dump synthesizes a unique index on id, named <table>_id_key' do
      dump = vanilla_dump_table(:vd_leaf)

      expect(dump).not_to match(/\bglobal: true\b/)
      expect(dump).to match(/t\.index \["id"\], name: "vd_leaf_id_key", unique: true\n  end\n\z/)
    end

    it 'does NOT synthesize anything in the default (non-vanilla) dump' do
      dump = dump_table(:vd_leaf)
      expect(dump).not_to include('vd_leaf_id_key')
    end
  end

  describe 'round-trip: the vanilla dump replays cleanly and gives every table real id-uniqueness' do
    it 'reloads all three tables and each has its own local unique constraint on id' do
      dumps = [ :vd_root, :vd_subroot, :vd_leaf ].map { |t| vanilla_dump_table(t) }

      conn.drop_table(:vd_leaf, if_exists: true)
      conn.drop_table(:vd_subroot, if_exists: true)
      conn.drop_table(:vd_root, if_exists: true)
      dumps.each { |d| conn.instance_eval(d) }

      [ :vd_root, :vd_subroot, :vd_leaf ].each do |t|
        has_own_uniqueness = conn.primary_keys(t.to_s) == [ 'id' ] ||
                              conn.indexes(t.to_s).any? { |i| i.unique && i.columns == [ 'id' ] }
        expect(has_own_uniqueness).to be(true), "#{t} has no local id-uniqueness after vanilla reload"
      end
    end
  end
end
