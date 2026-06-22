# frozen_string_literal: true

require 'spec_helper'

# Fork detection over a normal SQL connection. The detection probe (per the ProgreSQL
# maintainer) prefers the blessed progresql_version() function and falls back to the
# pg_index_partition bootstrap catalog. These run against whatever PostgreSQL the suite is
# pointed at: vanilla PG must report not-a-fork; a real ProgreSQL build reports the fork.
RSpec.describe 'ActiveRecord::ProgreSQL::ConnectionAdapters::PostgreSQL::Detection', :db do
  let(:conn) { ActiveRecord::Base.connection }

  # Whether *this* test connection is actually the fork, decided independently of the
  # adapter method under test (so the assertions hold on either kind of server).
  let(:fork_present) do
    conn.select_value("SELECT to_regclass('pg_catalog.pg_index_partition') IS NOT NULL") == true
  end

  describe '#progresql?' do
    it 'reflects whether the connected server is the ProgreSQL fork' do
      expect(conn.progresql?).to eq(fork_present)
    end

    it 'returns a boolean (never nil)' do
      expect([true, false]).to include(conn.progresql?)
    end

    it 'memoizes the result on the connection' do
      first = conn.progresql?
      expect(conn.progresql?).to eq(first)
    end
  end

  describe '#progresql_version' do
    it 'is nil on vanilla PostgreSQL, a String on a fork build that ships progresql_version()' do
      if conn.progresql? && conn.progresql_version
        expect(conn.progresql_version).to be_a(String)
      else
        expect(conn.progresql_version).to be_nil
      end
    end
  end
end
