# frozen_string_literal: true

require 'spec_helper'

# The ActiveRecord::Mesh dialect seam. active_record-mesh owns the generic multi-master
# machinery and must contain no `if progresql` branch; everything fork-specific reaches it
# through Dialect::Base, which this class implements.
#
# These are unit specs over a fake connection: the point is the DECISION LOGIC, which is where
# the failures this seam exists to prevent actually live. In particular the three severities —
# "couldn't check" must never be reported as "checked and fine", because that collapse is how a
# hollow index passed for seven weeks in production.
# Neither gem depends on the other, so active_record-mesh is not in this gem's bundle. Pick it
# up from a sibling checkout when one exists; skip the whole file otherwise, so the suite stays
# green for anyone who has only this gem.
ARPG_MESH_LOADED =
  begin
    sibling = File.expand_path('../../../../active_record-mesh/lib', __dir__)
    $LOAD_PATH.unshift(sibling) if File.directory?(sibling) && !$LOAD_PATH.include?(sibling)
    require 'active_record/mesh'
    require 'active_record/progresql/mesh_dialect'
    true
  rescue LoadError
    false
  end

RSpec.describe 'ActiveRecord::ProgreSQL::MeshDialect', if: ARPG_MESH_LOADED do
  let(:dialect) { ActiveRecord::ProgreSQL::MeshDialect.new }
  let(:mesh)    { ActiveRecord::Mesh::Dialect }

  # Answers whatever the SQL asks for, keyed on a fragment, so a spec states only the facts
  # it cares about. Anything unstubbed returns nil, which is how a real probe failure looks.
  def fake_conn(values = {}, rows = {})
    conn = Object.new
    # Longest matching fragment wins, so a specific key ("to_regproc('bt_page_stats')") is not
    # shadowed by a general one ("to_regproc") that happens to be declared first.
    pick = lambda do |table, sql|
      table.select { |frag, _| sql.include?(frag) }.max_by { |frag, _| frag.length }&.last
    end
    conn.define_singleton_method(:select_value) { |sql| pick.call(values, sql) }
    conn.define_singleton_method(:select_all) do |sql|
      Struct.new(:to_a).new(pick.call(rows, sql) || [])
    end
    conn
  end

  describe 'detection' do
    it 'claims a server exposing progresql_version()' do
      conn = fake_conn('to_regproc' => 't')
      expect(ActiveRecord::ProgreSQL::MeshDialect.detect?(conn)).to be true
    end

    it 'does not claim vanilla PostgreSQL' do
      conn = fake_conn('to_regproc' => 'f')
      expect(ActiveRecord::ProgreSQL::MeshDialect.detect?(conn)).to be false
    end

    it 'does not claim a server whose probe errors, rather than propagating' do
      conn = Object.new
      conn.define_singleton_method(:select_value) { |_| raise 'connection reset' }
      expect(ActiveRecord::ProgreSQL::MeshDialect.detect?(conn)).to be false
    end
  end

  describe 'capabilities' do
    # bt_index_check(heapallindexed => false) passes on a hollow spanning index. A passing
    # structural check is therefore not evidence of integrity, and the generic layer must refuse
    # to say healthy on that basis.
    it 'refuses to let a structural check stand in for integrity' do
      expect(dialect.structural_check_sufficient?).to be false
    end

    it 'strips the GLOBAL suffix so a fork def compares equal to a vanilla peer def' do
      fork_def = 'CREATE UNIQUE INDEX i ON t USING btree (id) GLOBAL'
      expect(dialect.normalize_index_def(fork_def)).to eq('CREATE UNIQUE INDEX i ON t USING btree (id)')
      expect(dialect.normalize_constraint_def('UNIQUE (id) GLOBAL')).to eq('UNIQUE (id)')
    end

    it 'leaves a definition without GLOBAL untouched' do
      plain = 'CREATE UNIQUE INDEX i ON t USING btree (id)'
      expect(dialect.normalize_index_def(plain)).to eq(plain)
    end
  end

  describe 'integrity_findings' do
    let(:indexes) { [{ 'indexname' => 'data_pkey' }] }

    # The rows IndexIntegrity.measure_coverage reads: the index's table, the one-statement
    # coverage count, and dead tuples.
    def measured(entries:, rows:, duplicate_pairs: 0)
      { "to_regproc('pg_catalog.pg_index_is_global')" => [{ 'present' => 't' }],
        'pg_index_is_global(i.indexrelid)' => indexes,
        'indrelid::regclass::text AS tbl' => [{ 'tbl' => 'data' }],
        'duplicate_pairs' => [{ 'entries' => entries, 'leaf_pages' => 10, 'dead_items' => 0,
                                'duplicate_pairs' => duplicate_pairs, 'rows' => rows }],
        'n_dead_tup' => [{ 'dead_tuples' => 0 }] }
    end

    # THE case this seam exists for. Without pageinspect the invariant cannot be measured, and
    # a node that could not be checked must not be indistinguishable from one that passed.
    it 'reports :unverifiable — never :pass — when pageinspect is absent' do
      conn = fake_conn('to_regproc' => 't', "to_regproc('bt_page_stats')" => 'f')
      findings = dialect.integrity_findings(conn, label: 'january')

      expect(findings.map(&:severity)).to eq([:unverifiable])
      expect(findings.first).to be_unverifiable
      expect(findings.first.latent_risk).to be true
      expect(findings.first.message).to match(/pageinspect/)
    end

    # Mesh's query helpers return nil on failure rather than raising, so nil is the signal
    # that the question could not be asked. It must land on :unverifiable, never on :pass --
    # a node that could not be measured is not a node that measured clean.
    it 'reports :unverifiable when the measurement cannot be taken' do
      conn = fake_conn("to_regproc('bt_page_stats')" => 't')
      conn.define_singleton_method(:select_all) { |_| raise 'permission denied' }
      findings = dialect.integrity_findings(conn, label: 'january')

      expect(findings.map(&:severity)).to eq([:unverifiable])
      expect(findings.first.latent_risk).to be true
    end

    it 'fails when the index holds FEWER entries than the tree holds rows' do
      conn = fake_conn(
        { "to_regproc('bt_page_stats')" => 't' },
        measured(entries: 1_261_486, rows: 1_595_088)
      )
      finding = dialect.integrity_findings(conn, label: 'january').first

      expect(finding).to be_fail
      expect(finding.latent_risk).to be true
      expect(finding.message).to match(/333602 of 1595088 rows are NOT indexed/)
    end

    it 'fails on duplicate entries even when the count matches' do
      conn = fake_conn(
        { "to_regproc('bt_page_stats')" => 't' },
        measured(entries: 3000, rows: 3000, duplicate_pairs: 1)
      )
      finding = dialect.integrity_findings(conn, label: 'january').first

      expect(finding).to be_fail
      expect(finding.message).to match(/1 duplicate index/)
    end

    it 'passes when entries and rows agree with no duplicates' do
      conn = fake_conn(
        { "to_regproc('bt_page_stats')" => 't' },
        measured(entries: 3000, rows: 3000)
      )
      finding = dialect.integrity_findings(conn, label: 'january').first

      expect(finding).to be_pass
      expect(finding.latent_risk).to be false
    end
  end

  describe 'repair_plan' do
    let(:failing) do
      mesh::Finding.new(severity: :fail, where: 'january/data_pkey', message: 'x',
                        scope: 'component', latent_risk: true)
    end

    # A rebuild is not safe under concurrent writes: a duplicate entry appeared on a live
    # primary whose cause is still unidentified. The precondition is STRUCTURED so the operator
    # task can refuse, rather than printing a warning and relying on whoever typed the command.
    it 'requires quiescence' do
      expect(dialect.repair_plan(failing).requires?(:quiescent)).to be true
    end

    it 'offers no plan for a passing finding' do
      passing = mesh::Finding.new(severity: :pass, where: 'january/data_pkey', message: 'x',
                                  scope: 'component', latent_risk: false)
      expect(dialect.repair_plan(passing)).to be_nil
    end

    it 'warns that USING INDEX cannot promote an existing spanning index' do
      expect(dialect.repair_plan(failing).warnings.join).to match(/USING INDEX/)
    end
  end

  describe 'planner visibility' do
    # A spanning index is skipped by the planner outright, so it reports idx_scan = 0 forever.
    # Any unused-index heuristic must exclude these: dropping one removes cross-child uniqueness
    # and, because nothing ever read it, no query gets slower to warn you.
    it 'reports spanning indexes as planner-invisible' do
      conn = fake_conn({}, "to_regproc('pg_catalog.pg_index_is_global')" => [{ 'present' => 't' }],
                           'pg_index_is_global(i.indexrelid)' => [
                         { 'indexname' => 'data_pkey' },
                         { 'indexname' => 'entity_id_global' }
                       ])
      expect(dialect.planner_invisible_indexes(conn)).to eq(%w[data_pkey entity_id_global])
    end
  end

  describe 'schema emit/prove' do
    it 'refuses a target dialect it cannot emit for' do
      expect { dialect.emit_schema_for(:mysql, StringIO.new) }.to raise_error(mesh::Unsupported)
    end

    it 'proves a schema through the vanilla replay harness, writing the SQL beside it' do
      allow(ActiveRecord::ProgreSQL::VanillaSchemaBuilder).to receive(:build!)
      expect(dialect.prove_schema('/x/vanilla_schema.rb')).to eq('/x/vanilla_schema.sql')
      expect(ActiveRecord::ProgreSQL::VanillaSchemaBuilder).to have_received(:build!)
        .with(vanilla_schema_path: '/x/vanilla_schema.rb', output_path: '/x/vanilla_schema.sql')
    end

    it 'never claims a proof that failed' do
      builder = ActiveRecord::ProgreSQL::VanillaSchemaBuilder
      allow(builder).to receive(:build!).and_raise(builder::Error, 'schema replay failed')
      expect { dialect.prove_schema('/x/vanilla_schema.rb') }.to raise_error(builder::Error)
    end
  end
end
