# frozen_string_literal: true

require 'spec_helper'

# Ported from claudepilot's mesh_index_integrity_spec.rb (the per-node half; the mesh-wide sweep
# is MeshIndexIntegrity's).
RSpec.describe ActiveRecord::ProgreSQL::IndexIntegrity do
  describe ".transition" do
    it "is nil on the very first check (no prior baseline) — seeds silently, never alarms" do
      expect(described_class.transition(nil, "corrupt")).to be_nil
      expect(described_class.transition(nil, "clean")).to be_nil
      expect(described_class.transition(nil, "unavailable")).to be_nil
    end

    it "is nil when the state doesn't change" do
      expect(described_class.transition("clean", "clean")).to be_nil
      expect(described_class.transition("corrupt", "corrupt")).to be_nil
      expect(described_class.transition("unavailable", "unavailable")).to be_nil
    end

    it "is :new_corruption on any move into corrupt from a non-corrupt state" do
      expect(described_class.transition("clean", "corrupt")).to eq(:new_corruption)
      expect(described_class.transition("unavailable", "corrupt")).to eq(:new_corruption)
    end

    it "is :fixed only on a move from corrupt back to clean" do
      expect(described_class.transition("corrupt", "clean")).to eq(:fixed)
    end

    # corrupt -> unavailable (e.g. lost the peer connection, or a permission change) is neither a
    # fix nor new damage — it's a visibility gap, not evidence the corruption is gone.
    it "is nil for any transition into or out of unavailable that isn't corrupt<->clean" do
      expect(described_class.transition("corrupt", "unavailable")).to be_nil
      expect(described_class.transition("clean", "unavailable")).to be_nil
      expect(described_class.transition("unavailable", "clean")).to be_nil
    end
  end

  describe ".coverage_verdict" do
    it "is :hollow whenever entries fall short of rows, by any margin" do
      expect(described_class.coverage_verdict(entries: 0, rows: 1)).to eq(:hollow)
      expect(described_class.coverage_verdict(entries: 16_125, rows: 24_312)).to eq(:hollow)   # january entity_id_global
      expect(described_class.coverage_verdict(entries: 672_843, rows: 1_006_998)).to eq(:hollow) # january data_pkey
    end

    # Leaf high keys (one per non-rightmost leaf page) only ever inflate `entries`, so the hollow
    # test is strictly conservative — it can under-report, never over-report.
    it "does not let high keys mask a hollow index" do
      expect(described_class.coverage_verdict(entries: 900, rows: 1_000, leaf_pages: 50)).to eq(:hollow)
    end

    it "is :ok across the observed healthy band" do
      expect(described_class.coverage_verdict(entries: 825_252, rows: 756_867, leaf_pages: 8_362, dead_items: 551, dead_tuples: 2_004)).to eq(:ok) # 1.09x
      expect(described_class.coverage_verdict(entries: 25_000, rows: 23_159, leaf_pages: 134, dead_items: 0, dead_tuples: 1)).to eq(:ok)           # 1.08x
    end

    it "is :ok at exactly the ratio boundary and :bloated past it" do
      expect(described_class.coverage_verdict(entries: 1_500, rows: 1_000)).to eq(:ok)
      expect(described_class.coverage_verdict(entries: 1_501, rows: 1_000)).to eq(:bloated)
    end

    it "catches a doubled parallel build, at both the measured and the january-shaped ratio" do
      expect(described_class.coverage_verdict(entries: 553_341, rows: 300_000, leaf_pages: 3_400)).to eq(:bloated)
      expect(described_class.coverage_verdict(entries: 48_400, rows: 24_312, leaf_pages: 240)).to eq(:bloated)
    end

    # Both conditions are required for :bloated. Vacuum lag is not the accumulation bug, and
    # sending an operator at the fork owner over an unvacuumed table wastes the alarm.
    it "does not call it :bloated when dead items and dead tuples explain the excess" do
      expect(described_class.coverage_verdict(entries: 5_000, rows: 1_000, dead_items: 2_000, dead_tuples: 2_500)).to eq(:ok)
      expect(described_class.coverage_verdict(entries: 5_000, rows: 1_000, dead_items: 10, dead_tuples: 10)).to eq(:bloated)
    end

    # An empty tree cannot be under-covered, and a ratio against zero rows is undefined.
    it "is :ok on an empty table whatever the entry count" do
      expect(described_class.coverage_verdict(entries: 0, rows: 0)).to eq(:ok)
      expect(described_class.coverage_verdict(entries: 500, rows: 0)).to eq(:ok)
    end
  end

  describe ".combined_state" do
    it "lets a malformed tree outrank any coverage reading" do
      expect(described_class.combined_state("corrupt", :hollow)).to eq("corrupt")
      expect(described_class.combined_state("corrupt", :ok)).to eq("corrupt")
    end

    # The whole point: bt_index_check blesses a hollow index. A "clean" structural verdict must
    # not be allowed to bury a coverage finding.
    it "surfaces hollow/bloated over a clean structural verdict" do
      expect(described_class.combined_state("clean", :hollow)).to eq("hollow")
      expect(described_class.combined_state("clean", :bloated)).to eq("bloated")
      expect(described_class.combined_state("clean", :ok)).to eq("clean")
    end

    # A real measurement beats a failed one — pageinspect and amcheck are granted separately, so
    # coverage can succeed where the structural check could not even run.
    it "surfaces a coverage finding even when the structural check was unavailable" do
      expect(described_class.combined_state("unavailable", :hollow)).to eq("hollow")
      expect(described_class.combined_state("unavailable", :bloated)).to eq("bloated")
    end

    it "does not upgrade unavailable to clean on a merely-ok coverage reading" do
      expect(described_class.combined_state("unavailable", :ok)).to eq("unavailable")
    end
  end

  describe "an index whose coverage could not be measured" do
    let(:conn) { instance_double(PG::Connection) }

    def unmeasurable_node(structural: "clean")
      allow(described_class).to receive(:discover_global_indexes).and_return([ "data_pkey" ])
      allow(described_class).to receive(:ensure_amcheck).and_return(structural != "unavailable")
      allow(described_class).to receive(:pageinspect_unavailable_reason)
        .and_return('pageinspect unavailable on peer: ERROR: extension "pageinspect" is not available')
      allow(described_class).to receive(:check_index)
        .and_return(described_class::Verdict.new(node: "peer", index: "data_pkey", state: structural, message: nil))
      described_class.check_node(conn, "peer").sole
    end

    it "is NEVER clean" do
      expect(unmeasurable_node.state).not_to eq("clean")
    end

    it "is reported as coverage_unavailable, a state of its own" do
      expect(unmeasurable_node.state).to eq("coverage_unavailable")
    end

    it "carries the reason it could not be measured, not a silent skip" do
      v = unmeasurable_node
      expect(v.message).to include("COULD NOT BE MEASURED")
      expect(v.message).to include("pageinspect")
      expect(v.coverage["verdict"]).to eq("unmeasured")
    end

    # Coverage must never be able to launder a structural failure into a milder one either.
    it "still reports corrupt when the structural check found real damage" do
      expect(unmeasurable_node(structural: "corrupt").state).to eq("corrupt")
    end

    it "still reports unavailable when neither check could run" do
      expect(unmeasurable_node(structural: "unavailable").state).to eq("unavailable")
    end
  end

  describe ".measure_coverage" do
    it "returns an :unmeasured reading rather than nil when the measurement raises" do
      conn = instance_double(PG::Connection)
      allow(described_class).to receive(:quote_literal).and_return("'data_pkey'")
      allow(described_class).to receive(:run).and_raise(StandardError, "function bt_page_stats(unknown, bigint) does not exist")

      reading = described_class.measure_coverage(conn, "data_pkey")

      expect(reading).not_to be_nil
      expect(reading).to be_unmeasured
      expect(reading.reason).to include("bt_page_stats")
      expect(described_class.combined_state("clean", reading.verdict)).to eq("coverage_unavailable")
    end
  end

  describe ".combined_state with an unmeasured coverage reading" do
    it "refuses to call a structurally-clean index clean" do
      expect(described_class.combined_state("clean", :unmeasured)).to eq("coverage_unavailable")
    end

    it "does not mask a real coverage finding" do
      expect(described_class.combined_state("clean", :hollow)).to eq("hollow")
      expect(described_class.combined_state("clean", :bloated)).to eq("bloated")
    end
  end

  describe "GLOBAL-index discovery failure" do
    it "raises DiscoveryFailed instead of reporting an empty index list" do
      conn = instance_double(PG::Connection)
      allow(described_class).to receive(:run).and_raise(StandardError, "permission denied for view pg_indexes")

      expect { described_class.discover_global_indexes(conn) }
        .to raise_error(described_class::DiscoveryFailed, /permission denied/)
    end
  end

  describe ".transition with the coverage states" do
    it "alarms on a move into hollow or bloated" do
      expect(described_class.transition("clean", "hollow")).to eq(:new_hollow)
      expect(described_class.transition("clean", "bloated")).to eq(:new_bloat)
      expect(described_class.transition("corrupt", "hollow")).to eq(:new_hollow)
    end

    # Steady state is not an alarm — same contract the corrupt baseline has always had.
    it "stays silent while a damage state persists" do
      expect(described_class.transition("hollow", "hollow")).to be_nil
      expect(described_class.transition("bloated", "bloated")).to be_nil
    end

    it "reports :fixed when any damage state returns to clean" do
      expect(described_class.transition("hollow", "clean")).to eq(:fixed)
      expect(described_class.transition("bloated", "clean")).to eq(:fixed)
      expect(described_class.transition("corrupt", "clean")).to eq(:fixed)
    end

    # A rebuild that leaves the index hollow again, or a hollow index that later reads bloated,
    # is a NEW finding and must re-alarm rather than pass as steady state.
    it "alarms when one damage state changes into another" do
      expect(described_class.transition("hollow", "bloated")).to eq(:new_bloat)
      expect(described_class.transition("bloated", "corrupt")).to eq(:new_corruption)
    end

    it "still says nothing about a visibility gap" do
      expect(described_class.transition("hollow", "unavailable")).to be_nil
      expect(described_class.transition("unavailable", "clean")).to be_nil
    end
  end

  describe "the deleted auto-REINDEX path" do
    it "exposes no REINDEX entry point at all" do
      %i[auto_reindex_enabled? should_reindex? reindex_outcome heal_corrupt! reindex_and_verify!
         run_reindex! reindex! reindex_alarm privileged_conn_for persist_reindex_outcome!].each do |m|
        expect(described_class).not_to respond_to(m), "IndexIntegrity.#{m} is back — REINDEX on a GLOBAL index empties it"
      end
    end
  end


  describe '.check_node on a real ProgreSQL tree', :progresql do
    let(:conn) { ActiveRecord::Base.connection }

    before do
      conn.execute(<<~SQL)
        DROP TABLE IF EXISTS ii_root CASCADE;
        CREATE TABLE ii_root (id integer NOT NULL, PRIMARY KEY (id) GLOBAL);
        CREATE TABLE ii_child_a () INHERITS (ii_root);
        CREATE TABLE ii_child_b () INHERITS (ii_root);
        INSERT INTO ii_child_a SELECT g FROM generate_series(1, 500) g;
        INSERT INTO ii_child_b SELECT g FROM generate_series(501, 900) g;
      SQL
    end

    after { conn.execute('DROP TABLE IF EXISTS ii_root CASCADE') }

    it 'measures every row of the tree as covered, and reads clean' do
      verdict = described_class.check_node(conn, 'local').find { |v| v.index == 'ii_root_pkey' }
      expect(verdict.state).to eq('clean')
      expect(verdict.coverage).to include('rows' => 900, 'verdict' => 'ok')
      expect(verdict.coverage['entries']).to be >= 900
    end

    it 'reads coverage_unavailable, never clean, when the host wrapper is named but missing' do
      allow(described_class).to receive(:pageinspect_unavailable_reason).and_return('pageinspect unavailable on local: no')
      verdict = described_class.check_node(conn, 'local').find { |v| v.index == 'ii_root_pkey' }
      expect(verdict.state).to eq('coverage_unavailable')
    end
  end

  # Discovery asks the fork, never the definition's text: a name, a partial index's predicate or
  # a comment can say GLOBAL without the index being one.
  describe '.discover_global_indexes on a real ProgreSQL tree', :progresql do
    let(:conn) { ActiveRecord::Base.connection }

    before do
      conn.execute(<<~SQL)
        DROP TABLE IF EXISTS gd_root CASCADE;
        CREATE TABLE gd_root (id integer NOT NULL, note text, PRIMARY KEY (id) GLOBAL);
        CREATE TABLE gd_child () INHERITS (gd_root);
        CREATE INDEX "gd_note GLOBAL" ON gd_child (note);
        CREATE INDEX gd_partial ON gd_child (id) WHERE note = ' GLOBAL';
        CREATE INDEX gd_commented ON gd_child (note);
        COMMENT ON INDEX gd_commented IS 'not a GLOBAL index';
      SQL
    end

    after { conn.execute('DROP TABLE IF EXISTS gd_root CASCADE') }

    it 'finds the GLOBAL index and none that merely say GLOBAL' do
      found = described_class.discover_global_indexes(conn).grep(/\Agd_/)
      expect(found).to eq(['gd_root_pkey'])

      # The text match it replaced claimed two of the impostors.
      like = conn.select_values("SELECT indexname FROM pg_indexes WHERE indexdef LIKE '% GLOBAL%' AND indexname LIKE 'gd_%'")
      expect(like).to include('gd_note GLOBAL', 'gd_partial')
    end
  end

  describe '.discover_global_indexes on a server without the fork' do
    it 'finds none, rather than failing, when pg_index_is_global does not exist' do
      conn = double('vanilla')
      allow(described_class).to receive(:run).with(conn, described_class::GLOBAL_FUNCTION_SQL).and_return([{ 'present' => 'f' }])
      expect(described_class.discover_global_indexes(conn)).to eq([])
    end
  end
end
