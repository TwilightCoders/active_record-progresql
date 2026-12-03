# frozen_string_literal: true

require "spec_helper"

# Ported from claudepilot's mesh_global_index_rebuild_spec.rb.
RSpec.describe ActiveRecord::ProgreSQL::GlobalIndexRebuild do
  subject(:rebuilder) { described_class.new(connection: double("conn")) }

  def fk(name, table, definition)
    described_class::ForeignKey.new(name: name, table: table, definition: definition)
  end

  def plan_for(constraint_backed: false, fks: [], definition: "CREATE UNIQUE INDEX entity_id_global ON public.entity USING btree (id) GLOBAL")
    described_class::Plan.new(
      index: "entity_id_global", table: "entity", definition: definition,
      constraint_backed: constraint_backed, constraint_name: (constraint_backed ? "data_pkey" : nil),
      constraint_type: (constraint_backed ? "p" : nil), foreign_keys: fks, derived_foreign_keys: 0
    )
  end

  describe "#statements_for" do
    # The order is the whole safety property: the FKs must be gone before the index can be
    # dropped, and back after it is recreated.
    it "drops dependent FKs, rebuilds the index, then re-adds them" do
      plan = plan_for(fks: [ fk("fk_ks_entity", "knowledge_snapshot", "FOREIGN KEY (entity_id) REFERENCES entity(id) ON DELETE CASCADE") ])

      expect(rebuilder.statements_for(plan)).to eq([
        "SET LOCAL max_parallel_maintenance_workers = 0",
        'ALTER TABLE knowledge_snapshot DROP CONSTRAINT "fk_ks_entity"',
        'DROP INDEX "entity_id_global"',
        "CREATE UNIQUE INDEX entity_id_global ON public.entity USING btree (id) GLOBAL",
        'ALTER TABLE knowledge_snapshot ADD CONSTRAINT "fk_ks_entity" FOREIGN KEY (entity_id) REFERENCES entity(id) ON DELETE CASCADE'
      ])
    end

    # The index is recreated from its own pg_get_indexdef, so the GLOBAL keyword (and the exact
    # column list) survives verbatim rather than being reconstructed by hand.
    it "recreates the index from its captured definition, GLOBAL included" do
      stmts = rebuilder.statements_for(plan_for)
      expect(stmts).to include(a_string_matching(/\bGLOBAL\b/))
      expect(stmts.grep(/REINDEX/i)).to be_empty
    end

    # data_pkey is a PRIMARY KEY: DROP INDEX is refused outright and it has to go through the
    # constraint.
    it "goes through ALTER TABLE for a constraint-backed index" do
      plan = plan_for(constraint_backed: true,
                      definition: "CREATE UNIQUE INDEX data_pkey ON public.data USING btree (id) GLOBAL")
      plan.table = "data"

      expect(rebuilder.statements_for(plan)).to eq([
        "SET LOCAL max_parallel_maintenance_workers = 0",
        'ALTER TABLE data DROP CONSTRAINT "data_pkey"',
        'ALTER TABLE data ADD CONSTRAINT "data_pkey" PRIMARY KEY (id) GLOBAL'
      ])
    end
  end

  describe "the parallel-build pin" do
    it "is the FIRST statement, before any DDL, so it applies to the CREATE" do
      plan = plan_for(fks: [ fk("fk_a", "t", "FOREIGN KEY (x) REFERENCES entity(id)") ])
      expect(rebuilder.statements_for(plan).first).to eq("SET LOCAL max_parallel_maintenance_workers = 0")
    end

    it "is present for every plan shape, with no size or eligibility condition" do
      [ plan_for, plan_for(constraint_backed: true), plan_for(fks: [ fk("f", "t", "FOREIGN KEY (x) REFERENCES entity(id)") ]) ].each do |plan|
        expect(rebuilder.statements_for(plan)).to include("SET LOCAL max_parallel_maintenance_workers = 0")
      end
    end
  end

  describe "#add_constraint_sql" do
    it "carries the GLOBAL keyword and a multi-column key through intact" do
      plan = plan_for(constraint_backed: true,
                      definition: "CREATE UNIQUE INDEX data_pkey ON public.data USING btree (id, tenant_id) GLOBAL")
      plan.table = "data"
      expect(rebuilder.add_constraint_sql(plan)).to eq('ALTER TABLE data ADD CONSTRAINT "data_pkey" PRIMARY KEY (id, tenant_id) GLOBAL')
    end

    it "refuses to guess when it cannot parse the key columns" do
      plan = plan_for(constraint_backed: true, definition: "something that is not an index definition")
      expect { rebuilder.add_constraint_sql(plan) }.to raise_error(/cannot parse key columns/)
    end
  end

  describe "#execute! guard rails" do
    it "refuses a constraint-backed index without an explicit confirmation" do
      allow(rebuilder).to receive(:plan).and_return(plan_for(constraint_backed: true))
      expect { rebuilder.execute!("data_pkey") }
        .to raise_error(ArgumentError, /CONFIRM_CONSTRAINT=1/)
    end

    # Belt-and-braces against the whole class being pointed at an ordinary index.
    it "refuses an index that does not exist", :db do
      expect { described_class.new(connection: ActiveRecord::Base.connection).plan("index_that_does_not_exist_anywhere") }
        .to raise_error(ArgumentError)
    end
  end

  describe "#failure_result" do
    def pg_error(sqlstate, message, detail)
      err = PG::Error.new(message)
      result = instance_double(PG::Result)
      allow(result).to receive(:error_field) do |field|
        { PG::Result::PG_DIAG_SQLSTATE => sqlstate, PG::Result::PG_DIAG_MESSAGE_DETAIL => detail }[field]
      end
      allow(err).to receive(:result).and_return(result)
      err
    end

    it "surfaces a duplicate key as the headline, with the server's own DETAIL verbatim" do
      err = pg_error(described_class::UNIQUE_VIOLATION,
                     'ERROR:  duplicate key value violates unique constraint "entity_id_global"',
                     "Key (id)=(4717adca-9c07-4496-97fd-b6a2a17281a0) already exists.")

      result = rebuilder.failure_result(plan_for, err, nil, Process.clock_gettime(Process::CLOCK_MONOTONIC))

      expect(result.ok).to be_falsey
      expect(result.duplicate_key?).to be true
      expect(result.headline).to include("DUPLICATE KEY")
      expect(result.headline).to include("Key (id)=(4717adca-9c07-4496-97fd-b6a2a17281a0) already exists.")
      expect(result.headline).to include("ROLLED BACK")
    end

    it "reports a non-duplicate failure as a plain rollback, not as a duplicate" do
      err = pg_error("42501", "ERROR:  permission denied", nil)
      result = rebuilder.failure_result(plan_for, err, nil, Process.clock_gettime(Process::CLOCK_MONOTONIC))

      expect(result.duplicate_key?).to be false
      expect(result.headline).to include("REBUILD FAILED")
      expect(result.headline).to include("nothing changed")
    end
  end

  # End to end on the fork: a real hollow-free tree, rebuilt in one transaction and verified by
  # coverage, with a referencing foreign key dropped and re-added around it.
  describe "#execute! on a real ProgreSQL tree", :progresql do
    let(:conn) { ActiveRecord::Base.connection }

    before do
      conn.execute(<<~SQL)
        CREATE EXTENSION IF NOT EXISTS pageinspect;
        DROP TABLE IF EXISTS gr_ref, gr_root CASCADE;
        CREATE TABLE gr_root (id integer NOT NULL);
        CREATE TABLE gr_child () INHERITS (gr_root);
        INSERT INTO gr_child SELECT g FROM generate_series(1, 300) g;
        CREATE UNIQUE INDEX gr_root_id_global ON gr_root (id) GLOBAL;
        CREATE TABLE gr_ref (root_id integer REFERENCES gr_root (id));
      SQL
    end

    after { conn.execute("DROP TABLE IF EXISTS gr_ref, gr_root CASCADE") }

    it "plans the FK around the rebuild, and rebuilds it verified by coverage" do
      fks = -> { conn.select_rows("SELECT conname, confrelid::regclass::text FROM pg_constraint WHERE conrelid = 'gr_ref'::regclass AND contype = 'f' ORDER BY 1") }
      before = fks.call # the root FK and the fork's per-child companion
      rebuild = described_class.new(connection: conn)
      plan = rebuild.plan("gr_root_id_global")
      expect(plan.foreign_keys.map(&:table)).to eq([ "gr_ref" ])

      result = rebuild.execute!("gr_root_id_global")
      expect(result.ok).to be(true), result.headline
      expect(result.after[:verdict]).to eq(:ok)
      expect(fks.call).to eq(before)
    end

    it "refuses an index that is not GLOBAL" do
      conn.execute("CREATE INDEX gr_child_local ON gr_child (id)")
      expect { described_class.new(connection: conn).plan("gr_child_local") }.to raise_error(ArgumentError, /not a GLOBAL index/)
    end
  end

end
