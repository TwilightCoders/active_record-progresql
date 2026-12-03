# frozen_string_literal: true

require 'set'
require 'time'

module ActiveRecord
  module ProgreSQL
    # The nightly check of every GLOBAL spanning index on this node and each configured mesh peer,
    # persisted through ActiveRecord::Mesh's Sink. Loaded only with active_record-mesh, like
    # MeshDialect, so neither gem depends on the other. Detects and alarms only; the repair is
    # GlobalIndexRebuild, operator-invoked.
    #
    # Damage alarms fire on a transition (clean -> damaged, damaged -> clean); the first run seeds
    # the baseline. "Could not measure" conditions are reconciled every run while true: a blind
    # spot must keep reading unhealthy, never alarm once and go quiet.
    module MeshIndexIntegrity
      SOURCE = 'index_integrity'
      HEARTBEAT_OP = 'index_integrity_heartbeat'
      ALARM_OP = 'index_corruption_new'
      FIXED_OP = 'index_corruption_fixed'
      UNREACHABLE_OP = 'index_integrity_peer_unreachable'
      HOLLOW_OP = 'index_hollow_detected'
      BLOATED_OP = 'index_bloat_detected'
      COVERAGE_UNAVAILABLE_OP = 'index_coverage_unavailable'
      DISCOVERY_FAILED_OP = 'index_discovery_failed'
      DISCOVERY_EMPTY_OP = 'index_discovery_empty'
      # A peer with no health credential (or on the transitional one): a configuration warning.
      PEER_UNCONFIGURED_OP = 'index_integrity_peer_unconfigured'

      # One op per damage state, so the alarm names the actual problem.
      TRANSITION_OPS = { new_corruption: ALARM_OP, new_hollow: HOLLOW_OP, new_bloat: BLOATED_OP }.freeze
      # Ongoing per-(node, index) damage ops; a `fixed` transition resolves them all.
      DAMAGE_OPS = [ALARM_OP, HOLLOW_OP, BLOATED_OP].freeze
      # Blind spots: degraded, not failing, when they are all that is open.
      WARNING_OPS = [PEER_UNCONFIGURED_OP, COVERAGE_UNAVAILABLE_OP].freeze

      # An open alarm first observed this long before the latest run is marked `stale`.
      STALE_AFTER = 6 * 3600

      Integrity = ProgreSQL::IndexIntegrity

      module_function

      def mesh = ::ActiveRecord::Mesh
      def sink = mesh.sink

      def sweep(now: Time.now)
        prev = last_heartbeat
        prev_verdicts = prev&.dig('verdicts') || []
        prev_states = prev_verdicts.to_h { |v| ["#{v['node']}|#{v['index']}", v['state']] }
        prev_counts = prev_verdicts.each_with_object(Hash.new(0)) { |v, h| h[v['node']] += 1 }

        verdicts = []
        alarms = []
        unreachable = []
        reached = []
        held = []
        holds = []
        checked_nodes = []

        verdicts.concat(check_node_guarded(ActiveRecord::Base.connection, 'local', alarms, checked_nodes))

        mesh::PeerDirectory.peers.each do |entry|
          label = entry.label
          unless entry.configured?
            alarms << { 'op' => PEER_UNCONFIGURED_OP, 'node' => label, 'peer' => entry.name,
                        'reason' => "#{entry.gap} — #{entry.name}'s GLOBAL indexes were NOT checked from this node" }
            next
          end
          alarms << { 'op' => PEER_UNCONFIGURED_OP, 'node' => label, 'peer' => entry.name, 'reason' => entry.warning } if entry.warning
          begin
            peer = mesh::Peer.connect(entry.conninfo)
            begin
              verdicts.concat(check_node_guarded(peer, label, alarms, checked_nodes))
            ensure
              peer.finish
            end
            reached << label
          rescue StandardError => e
            unreachable << label
            error = e.message.lines.first.to_s.strip
            if (hold = mesh.held_peer(name: entry.name, label: label, error: "#{e.class}: #{error}", now: now))
              held << label
              holds << hold.reason
              next
            end
            alarms << { 'op' => UNREACHABLE_OP, 'node' => label,
                        'reason' => "peer #{label} unreachable during index integrity check: #{error}" }
          end
        end

        verdicts.each do |v|
          key = "#{v.node}|#{v.index}"
          case (t = Integrity.transition(prev_states[key], v.state))
          when :new_corruption, :new_hollow, :new_bloat
            alarms << { 'op' => TRANSITION_OPS.fetch(t), 'node' => v.node, 'index' => v.index,
                        'message' => v.message, 'coverage' => v.coverage, 'reason' => Integrity.damage_reason(t, v) }
          when :fixed
            alarms << { 'op' => FIXED_OP, 'node' => v.node, 'index' => v.index,
                        'reason' => "#{v.node}:#{v.index} resolved (was #{prev_states[key]}, now clean)" }
          end
        end

        # Each unmeasurable index alarms every run for as long as it stays unmeasurable.
        verdicts.select { |v| v.state == 'coverage_unavailable' }.each do |v|
          alarms << { 'op' => COVERAGE_UNAVAILABLE_OP, 'node' => v.node, 'index' => v.index,
                      'reason' => "#{v.node}:#{v.index} is UNMEASURED — #{v.coverage&.dig('reason')}. " \
                                  'bt_index_check says the structure is fine, but it returns clean on a HOLLOW index, ' \
                                  "so this index's coverage is unknown and must not be read as healthy." }
        end

        # A node that reported indexes before and none now found nothing, which is not health.
        checked_nodes.each do |node|
          next unless verdicts.none? { |v| v.node == node } && prev_counts[node].positive?

          alarms << { 'op' => DISCOVERY_EMPTY_OP, 'node' => node,
                      'reason' => "#{node} reported #{prev_counts[node]} GLOBAL index(es) last run and reports NONE now — " \
                                  'zero findings here means zero measurements, not a clean bill of health' }
        end

        # A held peer keeps its last verdicts, so the run that reaches it judges transitions against
        # them rather than seeding silently.
        carried = prev_verdicts.select { |v| held.include?(v['node']) }

        { verdicts: verdicts, alarms: alarms, unreachable_peers: unreachable, reached_peers: reached,
          held_peers: held, holds: holds, carried_verdicts: carried }
      end

      # A discovery failure yields no verdicts, which must not read as "nothing wrong".
      def check_node_guarded(conn, label, alarms, checked_nodes)
        result = Integrity.check_node(conn, label)
        checked_nodes << label
        result
      rescue Integrity::DiscoveryFailed => e
        alarms << { 'op' => DISCOVERY_FAILED_OP, 'node' => label,
                    'reason' => "#{label}: could not discover GLOBAL indexes (#{e.message}) — this node was NOT checked; " \
                                'it is unmeasured, not healthy' }
        []
      end

      # Damage ops fire only on a transition and are resolved by the FIXED_OP transition. The rest
      # refire every run while true and reconcile; a held peer leaves its row as it was. Refuses
      # (false) when this process may not speak for the node.
      def record!(result, now: Time.now)
        return false unless mesh.records_node_verdict?

        first_seen = sink.open_alarms(source: SOURCE).to_h { |a| [[a['op'], a['alarm_key']], a['first_observed_at']] }
        stamp = lambda do |a, key|
          a.merge('alarm_key' => key, 'first_observed_at' => first_seen[[a['op'], key]] || now.utc.iso8601)
        end

        sink.snapshot!(source: SOURCE, op: HEARTBEAT_OP, now: now,
                       details: { 'recorded_at' => now.utc.iso8601,
                                  'verdicts' => result[:verdicts].map { |v| v.to_h.transform_keys(&:to_s) } +
                                                Array(result[:carried_verdicts]),
                                  'peers_unreachable' => result[:unreachable_peers],
                                  'peers_reached' => Array(result[:reached_peers]),
                                  'peers_held' => Array(result[:held_peers]),
                                  'holds' => Array(result[:holds]) })

        grouped = result[:alarms].group_by { |a| a['op'] }

        DAMAGE_OPS.each do |op|
          (grouped[op] || []).each do |a|
            sink.event!(source: SOURCE, op: op, handled: false, now: now, result: a['reason'],
                        details: stamp.call(a, damage_key(a)))
          end
        end
        (grouped[FIXED_OP] || []).each do |a|
          sink.event!(source: SOURCE, op: FIXED_OP, handled: true, now: now, result: a['reason'],
                      details: a.merge('alarm_key' => damage_key(a)), resolved_at: now)
          # "Now clean" clears every open damage op for this key.
          DAMAGE_OPS.each { |op| sink.resolve_alarm!(source: SOURCE, op: op, key: damage_key(a), now: now) }
        end

        reconcile!(grouped, UNREACHABLE_OP, now, stamp, pending: Array(result[:held_peers])) { |a| a['node'] }
        reconcile!(grouped, COVERAGE_UNAVAILABLE_OP, now, stamp) { |a| damage_key(a) }
        reconcile!(grouped, DISCOVERY_FAILED_OP, now, stamp) { |a| a['node'] }
        reconcile!(grouped, DISCOVERY_EMPTY_OP, now, stamp) { |a| a['node'] }
        reconcile!(grouped, PEER_UNCONFIGURED_OP, now, stamp) { |a| a['node'] }
        true
      end

      def damage_key(alarm) = "#{alarm['node']}|#{alarm['index']}"

      # `pending` keys have no verdict this run: their open rows are left alone.
      def reconcile!(grouped, op, now, stamp, pending: [], &key)
        current = (grouped[op] || []).map do |a|
          k = key.call(a)
          { key: k, op: op, result: a['reason'], details: stamp.call(a, k) }
        end
        current += pending.map { |k| { key: k, op: op, state: :pending } }
        sink.reconcile_alarms!(source: SOURCE, ops: op, current: current, now: now)
      end

      def last_heartbeat
        sink.last_snapshot(source: SOURCE, op: HEARTBEAT_OP)
      end

      def parse_time(value)
        value.to_s.empty? ? nil : Time.parse(value.to_s)
      rescue ArgumentError
        nil
      end

      # Fixes attached when read. Both are a human's: a health role created on the peer, or a
      # server image that ships pageinspect.
      def fix_for(alarm)
        case alarm[:op]
        when PEER_UNCONFIGURED_OP
          mesh::PeerDirectory.credential_fix(alarm[:peer]) if alarm[:peer]
        when COVERAGE_UNAVAILABLE_OP
          mesh.fix(:human, "approve running #{alarm[:node]}'s Postgres from an image that ships contrib (pageinspect); " \
                           'then CREATE EXTENSION pageinspect there')
        end
      end

      # Every open alarm, each with its own age: `checked_at` is the last run, but an alarm may be
      # from long before it. One first observed well before the latest run is marked `stale`.
      # A heartbeat or alarm that carries no parseable time is undatable: its time and staleness
      # read nil (unknown), never a raise, so a health endpoint reading this stays up.
      def last_summary(now: Time.now)
        hb = last_heartbeat
        return { checked_at: nil, healthy: nil, alarms: [], stale: nil } unless hb

        checked_at = parse_time(hb['recorded_at'])
        alarms = sink.open_alarms(source: SOURCE).map do |details|
          a = details.transform_keys(&:to_sym)
          observed = parse_time(a[:first_observed_at]) || checked_at
          a.merge(fix: fix_for(a), observed_at: observed&.utc&.iso8601, age_seconds: observed && (now - observed).round,
                  stale: observed && checked_at ? observed < checked_at - STALE_AFTER : nil)
        end.sort_by { |a| a[:observed_at].to_s }

        { checked_at: checked_at&.utc&.iso8601,
          healthy: alarms.empty?,
          warning: alarms.any? && alarms.all? { |a| WARNING_OPS.include?(a[:op]) },
          # At the top, so a summary-only reader cannot mistake an unrefreshed alarm for a current one.
          stale: checked_at ? alarms.any? { |a| a[:stale] } : nil,
          oldest_alarm_at: alarms.first&.dig(:observed_at),
          alarms: alarms }
      end
    end
  end
end
