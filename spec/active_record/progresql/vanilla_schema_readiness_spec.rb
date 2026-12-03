# frozen_string_literal: true

require "spec_helper"

# The readiness wait, with docker stubbed — so unlike the build specs beside it these run
# on a machine with no Docker at all, which is the point: the behaviour that matters here
# is how it REPORTS, and that should not be untestable without a container.
#
# On 2026-11-16 three specs failed with "scratch postgres:18 container never became ready
# within 120s". The container had in fact exited in under three seconds, because the Docker
# VM's disk was full and initdb could not create pg_wal. The old wait polled a corpse for
# two minutes and then blamed its own timer, so the investigation went to machine load.
RSpec.describe ActiveRecord::ProgreSQL::VanillaSchemaBuilder, "readiness" do
  let(:container) { "scratch_test" }

  # capture3 returns [out, err, status]; only the status is inspected for success.
  def status(ok)
    instance_double(Process::Status, success?: ok)
  end

  def stub_shell(&handler)
    allow(described_class).to receive(:capture3) { |*args| handler.call(args) }
  end

  before { allow(described_class).to receive(:sleep) }

  describe "when the container is ready" do
    it "returns once a real query against POSTGRES_DB succeeds" do
      stub_shell { |args| args.include?("psql") ? [ "1", "", status(true) ] : [ "", "", status(true) ] }

      expect(described_class.wait_for_ready!(container)).to be(true)
    end

    # ⛔ NOT pg_isready. The image's entrypoint runs a temporary server for initdb, and
    # pg_isready answers on its socket before POSTGRES_DB exists or TCP is listening — so it
    # would report ready while the very next thing we do still fails.
    it "asks with a query, never pg_isready" do
      seen = []
      stub_shell do |args|
        seen << args
        args.include?("psql") ? [ "1", "", status(true) ] : [ "", "", status(true) ]
      end

      described_class.wait_for_ready!(container)

      expect(seen.flatten).to include("psql", "SELECT 1")
      expect(seen.flatten).not_to include("pg_isready")
    end

    it "queries the database it is told to, so one wait serves both containers" do
      seen = []
      stub_shell do |args|
        seen << args
        args.include?("psql") ? [ "1", "", status(true) ] : [ "", "", status(true) ]
      end

      described_class.wait_for_ready!(container, db: "verify")

      expect(seen.flatten).to include("verify")
    end
  end

  # ⛔ THE REGRESSION. A dead container must fail IMMEDIATELY, naming its exit code and its
  # own logs — not after the full budget, blaming a timeout.
  describe "when the container died" do
    # stall: -1 so a liveness check that stops working makes these FAIL rather than spin
    # out the default 90s budget. The assertions below all name the died path, so a stall
    # message is a failure — which is exactly what should happen.
    def wait = described_class.wait_for_ready!(container, stall: -1)

    before do
      stub_shell do |args|
        if args.include?("psql")
          [ "", "", status(false) ]
        elsif args.include?("inspect")
          [ "exited 1", "", status(true) ]
        elsif args.include?("logs")
          [ "initdb: error: could not create directory \"…/pg_wal\": No space left on device", "", status(true) ]
        else
          [ "", "", status(true) ]
        end
      end
    end

    it "fails at once rather than waiting out the budget" do
      expect { wait }
        .to raise_error(described_class::Error, /exited \(exit 1\)/)
    end

    it "puts the container's own words in the message" do
      expect { wait }
        .to raise_error(described_class::Error, /No space left on device/)
    end

    it "does not describe it as a readiness timeout, because it was not one" do
      expect { wait }
        .to raise_error(described_class::Error) { |e| expect(e.message).not_to match(/never became ready/) }
    end

    it "says so plainly when the container is gone entirely" do
      stub_shell do |args|
        args.include?("inspect") ? [ "", "no such object", status(false) ] : [ "", "", status(false) ]
      end

      expect { wait }
        .to raise_error(described_class::Error, /disappeared/)
    end
  end

  # The question is not "how long has this taken" — on a loaded machine a cold initdb
  # legitimately takes minutes — but "is it still getting anywhere". A wall-clock budget
  # fails a healthy container because the machine is busy, which tells us nothing.
  describe "when the container is slow but still working" do
    it "does not give up while the log keeps growing" do
      calls = 0
      stub_shell do |args|
        if args.include?("psql")
          calls += 1
          [ "", "", status(calls > 40) ] # ready only after many polls
        elsif args.include?("inspect")
          [ "running 0", "", status(true) ]
        elsif args.include?("logs")
          [ "x" * calls, "", status(true) ] # growing: progress
        else
          [ "", "", status(true) ]
        end
      end

      expect(described_class.wait_for_ready!(container, stall: 0.5)).to be(true)
    end

    it "gives up once nothing new has happened for the stall budget" do
      stub_shell do |args|
        if args.include?("inspect")
          [ "running 0", "", status(true) ]
        elsif args.include?("logs")
          [ "frozen", "", status(true) ] # never grows
        else
          [ "", "", status(false) ]
        end
      end

      expect { described_class.wait_for_ready!(container, stall: -1) }
        .to raise_error(described_class::Error, /stopped making progress.*frozen/m)
    end

    it "honours an absolute cap even while progress continues" do
      calls = 0
      stub_shell do |args|
        if args.include?("inspect")
          [ "running 0", "", status(true) ]
        elsif args.include?("logs")
          calls += 1
          [ "x" * calls, "", status(true) ]
        else
          [ "", "", status(false) ]
        end
      end

      expect { described_class.wait_for_ready!(container, max: -1) }
        .to raise_error(described_class::Error, /still not ready/)
    end
  end

  describe "the cap" do
    it "is overridable for a machine that is simply slow" do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with(described_class::TIMEOUT_ENV, described_class::MAX_S).and_return("1800")

      expect(described_class.max_ready_s).to eq(1800)
    end

    it "falls back to the default on a nonsense value" do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with(described_class::TIMEOUT_ENV, described_class::MAX_S).and_return("soon")

      expect(described_class.max_ready_s).to eq(described_class::MAX_S)
    end
  end

  # ⛔ --rm auto-removes the container the instant it exits, taking its logs with it, which
  # is what made a dead container indistinguishable from a slow one.
  describe "the container it starts" do
    it "does not pass --rm, so the evidence survives the failure" do
      source = File.read(File.expand_path("../../../lib/active_record/progresql/vanilla_schema_builder.rb", __dir__))
      run_args = source[/"docker", "run".*?IMAGE/m]

      expect(run_args).not_to include("--rm")
    end
  end
end
