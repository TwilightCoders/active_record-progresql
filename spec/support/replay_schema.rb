# frozen_string_literal: true

# VanillaSchemaBuilder's replay command for this gem's specs, which have no Rails app and so no
# `bin/rails runner`: loads this bundle, ActiveRecord, this gem and active_record-mti's
# `inherits:`, then runs the script it is given.
ENV['BUNDLE_GEMFILE'] = File.expand_path('../../Gemfile', __dir__)
require 'bundler/setup'
require 'active_record'
require 'active_record/progresql'
require 'active_record/mti'
require 'active_record/mti/core_extension'
require 'active_record/mti/connection_adapters/postgresql/schema_statements'
require 'active_record/mti/connection_adapters/postgresql/adapter'
ActiveSupport.run_load_hooks(:active_record, ActiveRecord::Base)
ca = ActiveRecord::ConnectionAdapters
ActiveRecord::Base.prepend(ActiveRecord::MTI::CoreExtension)
ca::PostgreSQLAdapter.prepend(ActiveRecord::MTI::ConnectionAdapters::PostgreSQL::Adapter)
ca::PostgreSQLAdapter.prepend(ActiveRecord::MTI::ConnectionAdapters::PostgreSQL::SchemaStatements)
eval(ARGV.fetch(0)) # rubocop:disable Security/Eval
