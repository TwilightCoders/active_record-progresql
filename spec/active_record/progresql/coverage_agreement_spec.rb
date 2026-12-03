# frozen_string_literal: true

require 'spec_helper'

begin
  sibling = File.expand_path('../../../../active_record-mesh/lib', __dir__)
  $LOAD_PATH.unshift(sibling) if File.directory?(sibling) && !$LOAD_PATH.include?(sibling)
  require 'active_record/mesh'
  require 'active_record/progresql/mesh_dialect'
rescue LoadError
  nil # the doctor half skips
end

# The doctor (MeshDialect#integrity_findings) and the nightly check (IndexIntegrity) once
# measured GLOBAL-index coverage two ways, so one index could carry two numbers:
#   nightly (before): sum(bt_page_stats.live_items), which counts each non-rightmost leaf's high key
#   doctor  (before): every non-high-key leaf item, dead-marked ones included
# Both now read IndexIntegrity.measure_coverage: live, non-high-key entries, posting lists
# expanded. These run on real GLOBAL trees and compute the two old counts alongside, so the
# before and after numbers are stated, not assumed.
RSpec.describe 'GLOBAL index coverage: one measure for the doctor and the nightly', :progresql do
  let(:conn) { ActiveRecord::Base.connection }
  let(:integrity) { ActiveRecord::ProgreSQL::IndexIntegrity }

  before { conn.execute('CREATE EXTENSION IF NOT EXISTS pageinspect') }
  after { conn.execute('DROP TABLE IF EXISTS cov_root CASCADE') }

  def build_tree(rows, autovacuum: true)
    opts = autovacuum ? '' : ' WITH (autovacuum_enabled = off)'
    conn.execute(<<~SQL)
      DROP TABLE IF EXISTS cov_root CASCADE;
      CREATE TABLE cov_root (id integer NOT NULL, v integer, PRIMARY KEY (id) GLOBAL)#{opts};
      CREATE TABLE cov_a () INHERITS (cov_root)#{opts};
      CREATE TABLE cov_b () INHERITS (cov_root)#{opts};
      INSERT INTO cov_a SELECT g, 0 FROM generate_series(1, #{rows / 2}) g;
      INSERT INTO cov_b SELECT g, 0 FROM generate_series(#{rows / 2 + 1}, #{rows}) g;
    SQL
  end

  # The two counts each checker used before, from the same pages.
  def old_counts
    row = conn.select_one(<<~SQL)
      WITH leaf AS (
        SELECT b, s.btpo_next, s.live_items
          FROM generate_series(1, pg_relation_size('cov_root_pkey'::regclass) / 8192 - 1) b
          CROSS JOIN LATERAL bt_page_stats('cov_root_pkey', b) s WHERE s.type = 'l'
      ), items AS (
        SELECT l.btpo_next, i.itemoffset FROM leaf l CROSS JOIN LATERAL bt_page_items('cov_root_pkey', l.b) i
      )
      SELECT (SELECT sum(live_items) FROM leaf) AS nightly,
             count(*) FILTER (WHERE NOT (btpo_next <> 0 AND itemoffset = 1)) AS doctor
        FROM items
    SQL
    { nightly: row['nightly'].to_i, doctor: row['doctor'].to_i }
  end

  def nightly_entries = integrity.check_node(conn, 'local').find { |v| v.index == 'cov_root_pkey' }.coverage['entries']

  def doctor_message
    skip 'active_record-mesh not loaded' unless defined?(ActiveRecord::ProgreSQL::MeshDialect)
    ActiveRecord::ProgreSQL::MeshDialect.new.integrity_findings(conn, label: 'local')
                                         .find { |f| f.where == 'local/cov_root_pkey' }.message
  end

  it 'agreed before on a one-page index, and still agrees' do
    build_tree(200)
    expect(old_counts).to eq(nightly: 200, doctor: 200)
    expect(nightly_entries).to eq(200)
    expect(doctor_message).to eq('cov_root_pkey: 200 entries for 200 rows')
  end

  # Every non-rightmost leaf carries a high key: the nightly counted one phantom entry per leaf
  # page, enough to hide an index that many rows short.
  it 'diverged on a multi-page index, by one high key per leaf; now both read the rows exactly' do
    build_tree(100_000)
    before = old_counts
    expect(before[:doctor]).to eq(100_000)
    expect(before[:nightly]).to be > 100_000
    expect(nightly_entries).to eq(100_000)
    expect(doctor_message).to eq('cov_root_pkey: 100000 entries for 100000 rows')
  end

  # Dead-marked items stood in for rows in the doctor's count.
  it 'diverged on a churned index, where the doctor counted dead items; now both count live entries' do
    build_tree(20_000, autovacuum: false)
    6.times { conn.execute('UPDATE cov_a SET id = id WHERE id % 10 < 7') }
    before = old_counts
    live = nightly_entries
    expect(before[:doctor]).to be > live
    expect(before[:nightly]).to be > live
    expect(doctor_message).to eq("cov_root_pkey: #{live} entries for 20000 rows")
  end

  # Through the host's SECURITY DEFINER wrapper only page stats are visible, so the high keys
  # are subtracted from live_items; that equals the item-by-item count.
  it 'reads the same entries through a page-stats wrapper as item by item' do
    build_tree(100_000)
    conn.execute(<<~SQL)
      CREATE OR REPLACE FUNCTION public.spec_index_coverage(idx regclass)
      RETURNS TABLE (entries bigint, leaf_pages bigint, dead_items bigint) LANGUAGE sql AS $$
        SELECT coalesce(sum(s.live_items), 0)::bigint, count(*)::bigint, coalesce(sum(s.dead_items), 0)::bigint
          FROM generate_series(1, pg_relation_size(idx) / 8192 - 1) b
         CROSS JOIN LATERAL bt_page_stats(idx::text, b) s WHERE s.type = 'l'
      $$
    SQL
    integrity.coverage_function = 'public.spec_index_coverage(regclass)'
    expect(integrity.measure_coverage(conn, 'cov_root_pkey', via_function: true).entries).to eq(100_000)
  ensure
    integrity.coverage_function = nil
    conn.execute('DROP FUNCTION IF EXISTS public.spec_index_coverage(regclass)')
  end

  # The doctor reads a peer as a role that is not a superuser; pageinspect refuses it, so it must
  # measure through the host's wrapper exactly as the nightly check does.
  context 'as a role that is not a superuser' do
    before do
      build_tree(5_000)
      conn.execute(<<~SQL)
        DROP ROLE IF EXISTS cov_probe; CREATE ROLE cov_probe;
        GRANT SELECT ON cov_root, cov_a, cov_b TO cov_probe;
        CREATE OR REPLACE FUNCTION public.spec_index_coverage(idx regclass)
        RETURNS TABLE (entries bigint, leaf_pages bigint, dead_items bigint) LANGUAGE sql SECURITY DEFINER AS $$
          SELECT coalesce(sum(s.live_items), 0)::bigint, count(*)::bigint, coalesce(sum(s.dead_items), 0)::bigint
            FROM generate_series(1, pg_relation_size(idx) / 8192 - 1) b
           CROSS JOIN LATERAL bt_page_stats(idx::text, b) s WHERE s.type = 'l'
        $$;
        REVOKE ALL ON FUNCTION public.spec_index_coverage(regclass) FROM PUBLIC;
        GRANT EXECUTE ON FUNCTION public.spec_index_coverage(regclass) TO cov_probe;
      SQL
    end

    after do
      conn.execute('RESET ROLE')
      integrity.coverage_function = nil
      conn.execute('DROP FUNCTION IF EXISTS public.spec_index_coverage(regclass); DROP TABLE IF EXISTS cov_root CASCADE; DROP ROLE IF EXISTS cov_probe')
    end

    def as_probe
      conn.execute('SET ROLE cov_probe')
      yield
    ensure
      conn.execute('RESET ROLE')
    end

    it 'measures through the wrapper in the doctor, as in the nightly' do
      integrity.coverage_function = 'public.spec_index_coverage(regclass)'
      as_probe do
        expect(doctor_message).to eq('cov_root_pkey: 5000 entries for 5000 rows')
        expect(nightly_entries).to eq(5000)
      end
    end

    it 'names the role and the missing wrapper when it cannot measure' do
      as_probe do
        expect(doctor_message).to include('must be superuser', 'measured as role cov_probe', 'no coverage_function is set')
      end
    end
  end
end
