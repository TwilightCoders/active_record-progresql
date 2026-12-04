source 'https://rubygems.org'

gemspec

# Co-developed sibling: active_record-mti owns the `inherits:` DSL this gem composes with.
# Use the local checkout when it's present (it carries Rails 8.1 compatibility ahead of the
# published gem); otherwise fall back to the gemspec's development dependency.
mti_path = File.expand_path('../active_record-mti', __dir__)
if File.directory?(mti_path)
  gem 'active_record-mti', path: mti_path
else
  # The published active_record-mti predates Rails 8.1 (its create_table override breaks there),
  # so a checkout without the sibling (CI) takes its develop branch.
  gem 'active_record-mti', git: 'https://github.com/TwilightCoders/active_record-mti.git', branch: 'develop'
end

# Co-developed sibling: active_record-mesh owns the generic multi-master machinery; this gem
# registers the ProgreSQL dialect into it (mesh_dialect.rb). Neither gem depends on the other
# at runtime — this is test-only, so the dialect spec can exercise the real interface rather
# than a local copy of it.
mesh_path = File.expand_path('../active_record-mesh', __dir__)
if File.directory?(mesh_path)
  gem 'active_record-mesh', path: mesh_path
end
