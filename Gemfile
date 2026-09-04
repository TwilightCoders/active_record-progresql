source 'https://rubygems.org'

gemspec

# Co-developed sibling: active_record-mti owns the `inherits:` DSL this gem composes with.
# Use the local checkout when it's present (it carries Rails 8.1 compatibility ahead of the
# published gem); otherwise fall back to the gemspec's development dependency.
mti_path = File.expand_path('../active_record-mti', __dir__)
gem 'active_record-mti', path: mti_path if File.directory?(mti_path)

# Co-developed sibling: active_record-mesh owns the generic multi-master machinery; this gem
# registers the ProgreSQL dialect into it (mesh_dialect.rb). Neither gem depends on the other
# at runtime — this is test-only, so the dialect spec can exercise the real interface rather
# than a local copy of it.
mesh_path = File.expand_path('../active_record-mesh', __dir__)
if File.directory?(mesh_path)
  gem 'active_record-mesh', path: mesh_path
  # active_record-mesh's psql transport requires csv, which stopped being a default gem in
  # Ruby 3.4. Declared here so the dialect spec can load; it is really mesh's to declare.
  gem 'csv'
end
