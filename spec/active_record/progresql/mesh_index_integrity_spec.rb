# frozen_string_literal: true

require 'spec_helper'

# Ported from claudepilot's mesh_index_integrity_spec.rb (the sweep and persistence half),
# index_integrity_freshness_spec.rb and index_integrity_peer_sleep_spec.rb. Runs against
# active_record-mesh's in-process Memory sink.
ARPG_MESH_SWEEP_LOADED =
  begin
    sibling = File.expand_path('../../../../active_record-mesh/lib', __dir__)
    $LOAD_PATH.unshift(sibling) if File.directory?(sibling) && !$LOAD_PATH.include?(sibling)
    require 'active_record/mesh'
    require 'active_record/progresql/mesh_index_integrity'
    true
  rescue LoadError
    false
  end

RSpec.describe 'ActiveRecord::ProgreSQL::MeshIndexIntegrity', if: ARPG_MESH_SWEEP_LOADED do
  let(:subject_module) { ActiveRecord::ProgreSQL::MeshIndexIntegrity }
  let(:integrity) { ActiveRecord::ProgreSQL::IndexIntegrity }
  let(:mesh) { ActiveRecord::Mesh }
  let(:sink) { mesh::Sink::Memory.new }
  let(:now) { Time.parse('2026-12-01T04:12:00Z') }

  around do |ex|
    saved = mesh.sink
    mesh.sink = sink
    ex.run
  ensure
    mesh.sink = saved
    mesh.peer_hold = nil
  end

  def m = subject_module
  def rows(op) = sink.where(source: m::SOURCE, op: op)
  def open_rows(op) = rows(op).select { |r| r.resolved_at.nil? }
  def result(alarms:, verdicts: []) = { verdicts: verdicts, alarms: alarms, unreachable_peers: [] }
  def verdict(node, state = 'clean') = integrity::Verdict.new(node: node, index: 'data_pkey', state: state, message: nil)

  def node(name, host:, port:) = mesh::Topology.new('nodes' => { name => { 'host' => host, 'port' => port } }).node(name)

  def entry(name, host: '100.116.14.78', port: 5433)
    mesh::PeerDirectory::Entry.new(name: name, node: node(name, host: host, port: port), source: "MESH_#{name.upcase}_HEALTH_URL",
                                   conninfo: { host: host, port: port, dbname: 'cp' })
  end

  describe '.record! alarm lifecycle' do
    let(:key) { { 'node' => 'local', 'index' => 'data_pkey' } }

    it 'resolves a corruption alarm when the paired FIXED_OP transition fires' do
      m.record!(result(alarms: [key.merge('op' => m::ALARM_OP, 'reason' => 'x')]), now: now)
      m.record!(result(alarms: [key.merge('op' => m::FIXED_OP, 'reason' => 'y')]), now: now + 60)
      expect(rows(m::ALARM_OP).sole.resolved_at).not_to be_nil
      expect(m.last_summary(now: now + 60)[:healthy]).to be(true)
    end

    it 'opens a hollow alarm on its own op, not folded into the corruption op' do
      m.record!(result(alarms: [key.merge('op' => m::HOLLOW_OP, 'reason' => 'hollow')]), now: now)
      expect(rows(m::HOLLOW_OP).size).to eq(1)
      expect(rows(m::ALARM_OP)).to be_empty
      expect(m.last_summary(now: now)[:healthy]).to be(false)
    end

    # "Now clean" is one fact and must clear every damage op open for the key, and only that key.
    it 'resolves every open damage op for the fixed key, and no other key' do
      m.record!(result(alarms: [
        key.merge('op' => m::ALARM_OP, 'reason' => 'c'), key.merge('op' => m::HOLLOW_OP, 'reason' => 'h'),
        key.merge('op' => m::BLOATED_OP, 'reason' => 'b'),
        { 'op' => m::HOLLOW_OP, 'node' => 'local', 'index' => 'entity_id_global', 'reason' => 'h' }
      ]), now: now)
      m.record!(result(alarms: [key.merge('op' => m::FIXED_OP, 'reason' => 'f')]), now: now + 60)

      still_open = m::DAMAGE_OPS.flat_map { |op| open_rows(op) }
      expect(still_open.map { |r| r.details['index'] }).to eq(['entity_id_global'])
    end

    # An ongoing condition, not an event: it collapses rather than spawning a row a night, and
    # clears on its own once the node becomes measurable.
    it 'collapses an unmeasured index while true and resolves it once coverage works' do
      unmeasured = key.merge('op' => m::COVERAGE_UNAVAILABLE_OP, 'node' => 'peer', 'reason' => 'UNMEASURED')
      2.times { |i| m.record!(result(alarms: [unmeasured]), now: now + i) }
      expect(rows(m::COVERAGE_UNAVAILABLE_OP).sole.occurrences).to eq(2)

      m.record!(result(alarms: []), now: now + 2)
      expect(rows(m::COVERAGE_UNAVAILABLE_OP).sole.resolved_at).not_to be_nil
      expect(m.last_summary(now: now + 2)[:healthy]).to be(true)
    end

    it 'reads unmeasured coverage and a missing credential as a warning, and fails beside any real finding' do
      gap = key.merge('op' => m::COVERAGE_UNAVAILABLE_OP, 'node' => 'peer', 'reason' => 'unmeasured')
      credential = { 'op' => m::PEER_UNCONFIGURED_OP, 'node' => 'another', 'peer' => 'another', 'reason' => 'missing credential' }
      m.record!(result(alarms: [gap, credential]), now: now)
      expect(m.last_summary(now: now)).to include(healthy: false, warning: true)

      [m::ALARM_OP, m::HOLLOW_OP, m::BLOATED_OP, m::UNREACHABLE_OP, m::DISCOVERY_FAILED_OP, m::DISCOVERY_EMPTY_OP].each do |op|
        sink.clear!
        m.record!(result(alarms: [gap, key.merge('op' => op, 'reason' => 'confirmed failure')]), now: now)
        expect(m.last_summary(now: now)).to include(healthy: false, warning: false), op
      end
    end

    it 'names the human as the fixer of a missing credential and of an unmeasurable index' do
      m.record!(result(alarms: [
        { 'op' => m::PEER_UNCONFIGURED_OP, 'node' => '100.116.14.78:5433', 'peer' => 'january', 'reason' => 'gap' },
        { 'op' => m::COVERAGE_UNAVAILABLE_OP, 'node' => 'november', 'index' => 'data_pkey', 'reason' => 'UNMEASURED' }
      ]), now: now)
      fixes = m.last_summary(now: now)[:alarms].to_h { |a| [a[:op], a[:fix]] }
      expect(fixes[m::PEER_UNCONFIGURED_OP]).to eq(mesh::PeerDirectory.credential_fix('january'))
      expect(fixes[m::COVERAGE_UNAVAILABLE_OP]).to include('by' => 'operator', 'action' => include("november's Postgres", 'pageinspect'))
    end

    it 'collapses a repeated peer-unreachable alarm instead of adding a row every run' do
      unreachable = { 'op' => m::UNREACHABLE_OP, 'node' => 'peer', 'reason' => 'unreachable' }
      2.times { |i| m.record!(result(alarms: [unreachable]), now: now + i) }
      expect(rows(m::UNREACHABLE_OP).sole.occurrences).to eq(2)
    end

    it 'records nothing when this process may not speak for the node' do
      mesh.records_node_verdict = false
      expect(m.record!(result(alarms: [key.merge('op' => m::HOLLOW_OP, 'reason' => 'h')]))).to be(false)
      expect(sink.rows).to be_empty
    ensure
      mesh.records_node_verdict = nil
    end
  end

  describe '.last_summary freshness' do
    it 'reports nothing checked when no run has ever recorded' do
      expect(m.last_summary).to include(checked_at: nil, healthy: nil)
    end

    it 'marks an alarm the latest run did not re-confirm stale, with when it was first observed' do
      m.record!(result(alarms: [{ 'op' => m::HOLLOW_OP, 'node' => 'local', 'index' => 'data_pkey', 'reason' => 'h' }]), now: now - 11 * 86_400)
      m.record!(result(alarms: []), now: now - 1800)

      summary = m.last_summary(now: now)
      alarm = summary[:alarms].sole
      expect(alarm).to include(stale: true, index: 'data_pkey', node: 'local')
      expect(Time.parse(alarm[:observed_at])).to eq(now - 11 * 86_400)
      expect(alarm[:age_seconds]).to be > 10 * 86_400
      expect(summary).to include(stale: true, oldest_alarm_at: alarm[:observed_at])
    end

    # A condition re-confirmed every run keeps the time it was FIRST seen, not the latest run's.
    it 'keeps a reconciled alarm first-seen time across the runs that re-confirm it' do
      gap = { 'op' => m::DISCOVERY_FAILED_OP, 'node' => 'peer', 'reason' => 'could not discover' }
      m.record!(result(alarms: [gap]), now: now - 86_400)
      m.record!(result(alarms: [gap]), now: now)
      expect(Time.parse(m.last_summary(now: now)[:alarms].sole[:observed_at])).to eq(now - 86_400)
    end

    # Every heartbeat written before the cutover lacks recorded_at; a health endpoint reads this.
    it 'reads a heartbeat with no recorded_at as undated, never raising' do
      sink.snapshot!(source: m::SOURCE, op: m::HEARTBEAT_OP, now: now,
                     details: { 'verdicts' => [], 'peers_unreachable' => [], 'holds' => [] })
      sink.event!(source: m::SOURCE, op: m::HOLLOW_OP, handled: false, now: now, result: 'h',
                  details: { 'node' => 'local', 'index' => 'data_pkey', 'alarm_key' => 'local|data_pkey' })

      summary = m.last_summary(now: now)
      expect(summary).to include(checked_at: nil, healthy: false, stale: nil)
      expect(summary[:alarms].sole).to include(observed_at: nil, age_seconds: nil, stale: nil)
    end

    it 'reads an unparseable recorded_at as undated' do
      sink.snapshot!(source: m::SOURCE, op: m::HEARTBEAT_OP, now: now, details: { 'recorded_at' => 'garbage' })
      expect(m.last_summary(now: now)).to include(checked_at: nil, healthy: true, stale: nil)
    end

    it 'is not stale when nothing is wrong' do
      m.record!(result(alarms: []), now: now)
      expect(m.last_summary(now: now)).to include(healthy: true, stale: false)
    end
  end

  describe '.sweep', :db do
    before { allow(integrity).to receive(:check_node) { |_conn, label| [verdict(label)] } }

    it 'turns a discovery failure into a node-level alarm, never a silent clean run' do
      allow(mesh::PeerDirectory).to receive(:peers).and_return([])
      allow(integrity).to receive(:check_node).and_raise(integrity::DiscoveryFailed, 'permission denied for view pg_indexes')
      alarm = m.sweep(now: now)[:alarms].sole
      expect(alarm).to include('op' => m::DISCOVERY_FAILED_OP, 'node' => 'local')
      expect(alarm['reason']).to include('unmeasured, not healthy')
    end

    it 'alarms when a node that reported indexes reports none' do
      allow(mesh::PeerDirectory).to receive(:peers).and_return([])
      m.record!(m.sweep(now: now), now: now)
      allow(integrity).to receive(:check_node).and_return([])
      expect(m.sweep(now: now + 60)[:alarms].map { |a| a['op'] }).to include(m::DISCOVERY_EMPTY_OP)
    end

    it 'alarms on a transition, not on steady state' do
      allow(mesh::PeerDirectory).to receive(:peers).and_return([])
      m.record!(m.sweep(now: now), now: now)
      allow(integrity).to receive(:check_node) { |_conn, label| [verdict(label, 'hollow')] }
      first = m.sweep(now: now + 60)
      expect(first[:alarms].map { |a| a['op'] }).to eq([m::HOLLOW_OP])
      m.record!(first, now: now + 60)
      expect(m.sweep(now: now + 120)[:alarms]).to be_empty
    end

    context 'with a peer this node has no health credential for' do
      let(:gap) { mesh::PeerDirectory::Entry.new(name: 'january', node: node('january', host: '100.116.14.78', port: 5433), gap: mesh::PeerDirectory.gap_reason('january')) }

      before { allow(mesh::PeerDirectory).to receive(:peers).and_return([gap]) }

      it 'never reads pg_subscription.subconninfo, and names the missing credential' do
        conn = ActiveRecord::Base.connection
        allow(conn).to receive(:select_all).and_call_original
        alarm = m.sweep(now: now)[:alarms].find { |a| a['op'] == m::PEER_UNCONFIGURED_OP }
        expect(conn).not_to have_received(:select_all).with(/subconninfo/, any_args)
        expect(alarm['node']).to eq('100.116.14.78:5433')
        expect(alarm['reason']).to include('no health credential for january', 'MESH_JANUARY_HEALTH_URL', 'NOT checked')
      end

      it 'on the transitional credential, checks the peer and records the provisioning warning' do
        borrowed = mesh::PeerDirectory::Entry.new(name: 'january', node: gap.node, source: 'pg_subscription',
                                                  conninfo: { host: '100.116.14.78', port: 5433 },
                                                  warning: mesh::PeerDirectory.fallback_warning('january'))
        allow(mesh::PeerDirectory).to receive(:peers).and_return([borrowed])
        peer = instance_double(PG::Connection, finish: nil)
        allow(mesh::Peer).to receive(:connect).and_return(peer)

        res = m.sweep(now: now)
        expect(integrity).to have_received(:check_node).with(peer, '100.116.14.78:5433')
        expect(res[:alarms].find { |a| a['op'] == m::PEER_UNCONFIGURED_OP }['reason']).to include('provision MESH_JANUARY_HEALTH_URL')
      end
    end

    # 2026-11-30: november's daily run found january asleep and recorded a day-long finding.
    context 'a peer the host expects to be dark' do
      let(:label) { '100.116.14.78:5433' }

      before do
        allow(mesh::PeerDirectory).to receive(:peers).and_return([entry('january')])
        allow(mesh::Peer).to receive(:connect).and_raise(PG::ConnectionBad, 'timeout expired')
        mesh.peer_hold = ->(name:, label:, error:, now:) { Struct.new(:reason).new("#{name} asleep") }
      end

      it 'raises nothing, records it held, and leaves an alarm already open for it as it was' do
        mesh.peer_hold = nil
        m.record!(m.sweep(now: now - 86_400), now: now - 86_400)
        expect(open_rows(m::UNREACHABLE_OP).size).to eq(1)

        mesh.peer_hold = ->(name:, label:, error:, now:) { Struct.new(:reason).new("#{name} asleep") }
        res = m.sweep(now: now)
        expect(res[:alarms].map { |a| a['op'] }).not_to include(m::UNREACHABLE_OP)
        expect(res).to include(held_peers: [label], holds: ['january asleep'])
        m.record!(res, now: now)
        expect(open_rows(m::UNREACHABLE_OP).size).to eq(1)
        expect(m.last_heartbeat).to include('peers_held' => [label], 'peers_unreachable' => [label])
      end

      # The next reachable run must compare against january's last real verdicts, or a
      # transition that happened in the sleep would seed silently.
      it "carries the peer's last verdicts forward, so the run that reaches it judges the transition" do
        m.record!(result(alarms: [], verdicts: [verdict('local'), verdict(label)]), now: now - 86_400)
        m.record!(m.sweep(now: now), now: now)
        expect(m.last_heartbeat['verdicts'].map { |v| v['node'] }).to contain_exactly('local', label)

        allow(mesh::Peer).to receive(:connect).and_return(instance_double(PG::Connection, finish: nil))
        allow(integrity).to receive(:check_node) { |_conn, l| [verdict(l, l == label ? 'corrupt' : 'clean')] }
        expect(m.sweep(now: now + 3600)[:alarms].map { |a| a['op'] }).to include(m::ALARM_OP)
      end
    end

    it 'alarms on the first miss of a peer the host does not hold' do
      allow(mesh::PeerDirectory).to receive(:peers).and_return([entry('november', host: '100.114.12.92', port: 5432)])
      allow(mesh::Peer).to receive(:connect).and_raise(PG::ConnectionBad, 'timeout expired')
      m.record!(m.sweep(now: now), now: now)
      expect(open_rows(m::UNREACHABLE_OP).sole.result).to include('unreachable during index integrity check', 'timeout expired')
    end
  end
end
