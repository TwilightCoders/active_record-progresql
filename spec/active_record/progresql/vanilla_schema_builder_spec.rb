# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Ported from claudepilot's mesh_vanilla_schema_builder_spec.rb. Needs a working Docker.
RSpec.describe ActiveRecord::ProgreSQL::VanillaSchemaBuilder do
  around do |example|
    described_class.replay_command = [ "ruby", File.expand_path("../../support/replay_schema.rb", __dir__) ]
    example.run
  ensure
    described_class.replay_command = nil
  end

  def sh(*args) = described_class.capture3(*args)

  def docker_available?
    system("which docker > /dev/null 2>&1") && system("docker ps > /dev/null 2>&1")
  end

  around do |example|
    Dir.mktmpdir { |dir| @tmp = dir; example.run }
  end

  let(:vanilla_schema_path) { File.join(@tmp, "vanilla_schema.rb") }
  let(:output_path) { File.join(@tmp, "vanilla_schema.sql") }

  def write_fixture_schema!
    File.write(vanilla_schema_path, <<~RUBY)
      ActiveRecord::Schema[8.1].define(version: 1) do
        create_table "vsb_root", id: :uuid, force: :cascade do |t|
          t.string "name"
        end
        create_table "vsb_root_child", inherits: 'vsb_root' do |t|
          t.string "kind"
        end
        create_table "vsb_ref_to_root", id: :uuid, force: :cascade do |t|
          t.uuid "root_id"
        end
        add_foreign_key "vsb_ref_to_root", "vsb_root", column: "root_id"

        create_table "vsb_leaf", id: :uuid, force: :cascade do |t|
          t.string "name"
        end
        create_table "vsb_ref_to_leaf", id: :uuid, force: :cascade do |t|
          t.uuid "leaf_id"
        end
        add_foreign_key "vsb_ref_to_leaf", "vsb_leaf", column: "leaf_id"
      end
    RUBY
  end

  it "builds a real, self-contained SQL artifact: loadable, ALL FKs stripped (blanket, by design)" do
    skip "docker not available in this environment" unless docker_available?

    write_fixture_schema!
    described_class.build!(vanilla_schema_path: vanilla_schema_path, output_path: output_path)

    expect(File).to exist(output_path)
    sql = File.read(output_path)
    expect(sql).to include("CREATE TABLE public.vsb_root")
    expect(sql).to include("CREATE TABLE public.vsb_root_child")
    expect(sql).to include("CREATE TABLE public.vsb_leaf")

    real_ddl = sql.lines.reject { |l| l.start_with?("--") }.join
    expect(real_ddl).not_to match(/FOREIGN KEY \(root_id\) REFERENCES (public\.)?vsb_root/)
    expect(real_ddl).not_to match(/FOREIGN KEY \(leaf_id\) REFERENCES (public\.)?vsb_leaf/)
    expect(sql).to include("vsb_ref_to_root") # header documents both omissions
    expect(sql).to include("vsb_ref_to_leaf")

    verify_container = "progresql_vsb_spec_verify_#{SecureRandom.hex(4)}"
    begin
      _out, err, status = sh(
        "docker", "run", "-d", "--name", verify_container,
        "-e", "POSTGRES_PASSWORD=verify", "-e", "POSTGRES_DB=verify",
        "postgres:18"
      )
      raise "failed to start verify container: #{err}" unless status.success?

      # The SAME readiness wait the builder uses, not a second copy. This was its own loop
      # with a 30s budget and no logs on failure — tighter than the builder's and just as
      # blind, so when Docker filled up it reported "verify container never became ready"
      # and said nothing about why.
      described_class.wait_for_ready!(verify_container, db: "verify")

      sh("docker", "cp", output_path, "#{verify_container}:/tmp/verify.sql")
      _o, load_err, load_status = sh(
        "docker", "exec", verify_container, "psql", "-U", "postgres", "-d", "verify",
        "-v", "ON_ERROR_STOP=1", "-f", "/tmp/verify.sql"
      )
      expect(load_status).to be_success, "artifact failed to load into a fresh scratch postgres:18: #{load_err}"

      tables, = sh(
        "docker", "exec", verify_container, "psql", "-U", "postgres", "-d", "verify", "-tA",
        "-c", "SELECT string_agg(table_name, ',') FROM information_schema.tables WHERE table_schema='public'"
      )
      expect(tables).to include("vsb_root")
      expect(tables).to include("vsb_leaf")

      fk_sources, = sh(
        "docker", "exec", verify_container, "psql", "-U", "postgres", "-d", "verify", "-tA",
        "-c", "SELECT count(*) FROM pg_constraint WHERE contype='f'"
      )
      expect(fk_sources.strip).to eq("0") # blanket strip — nothing applied, not even the safe one
    ensure
      sh("docker", "rm", "-f", "-v", verify_container)
    end
  end

  it "tears the scratch container down even when the schema fails to load" do
    skip "docker not available in this environment" unless docker_available?

    File.write(vanilla_schema_path, "raise 'deliberate failure for this spec'")

    expect { described_class.build!(vanilla_schema_path: vanilla_schema_path, output_path: output_path) }
      .to raise_error(described_class::Error, /schema replay failed/)

    leftover, = sh("docker", "ps", "-aq", "--filter", "name=#{described_class.container_prefix}_")
    expect(leftover.strip).to be_empty
  end

  it "never touches the calling process's own ActiveRecord::Base connection, even on failure", :db do
    skip "docker not available in this environment" unless docker_available?

    original_database = ActiveRecord::Base.connection_db_config.database
    File.write(vanilla_schema_path, "raise 'deliberate failure for this spec'")

    expect { described_class.build!(vanilla_schema_path: vanilla_schema_path, output_path: output_path) }
      .to raise_error(described_class::Error, /schema replay failed/)

    expect(ActiveRecord::Base.connection_db_config.database).to eq(original_database)
  end
end
