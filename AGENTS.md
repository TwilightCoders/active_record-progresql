# active_record-progresql

`active_record-progresql` teaches ActiveRecord's PostgreSQL adapter to **express** and
**round-trip** the schema features of [ProgreSQL](https://github.com/TwilightCoders/progresql)
(a PostgreSQL fork) so `schema.rb` can stay canonical instead of being forced onto
`schema_format = :sql`.

ProgreSQL adds two things vanilla AR cannot emit or dump:

- **GLOBAL spanning indexes** — true cross-partition / cross-inheritance-child `PRIMARY KEY` /
  `UNIQUE` (vanilla PG only enforces per-table, or forces the partition key into the constraint).
- **Cross-child foreign keys** — a FK to an inheritance/partition root that resolves into any
  typed child.

The **only DSL primitive** is `global:` on an index / primary key. Cross-child FKs need *no* new
DSL — a standard `add_foreign_key` to a root resolves into children automatically *because* the
referenced index is GLOBAL (engine-side).

```ruby
create_table :data, id: :uuid, global: true                    # PRIMARY KEY (id) GLOBAL
add_index :entity, :id, unique: true, global: true             # UNIQUE (id) GLOBAL
t.index :id, unique: true, global: true
```

A global primary key rides on `id:` (not `primary_key:`, which names the PK column in AR) and
emits a table-level `PRIMARY KEY (id) GLOBAL`: the fork accepts `GLOBAL` only on a table
constraint or `CREATE INDEX`.

The **load-bearing feature is the schema-dumper round-trip**: `db:schema:dump` must re-emit
`global: true` so the fork features survive a dump and `schema.rb` is not lossy.

## What exists

GLOBAL index and primary-key DDL, GLOBAL-aware index introspection and the dump round-trip,
fork detection (`connection.progresql?` / `progresql_version`), cross-child FKs through a plain
`add_foreign_key`, `VanillaDump` (a dumper mode that emits stock-PostgreSQL-compliant schema:
`global: true` is dropped), GLOBAL index operations (`IndexIntegrity`, `GlobalIndexRebuild`,
`VanillaSchemaBuilder` and their rake tasks), and the `ActiveRecord::Mesh` integration
(`mesh_dialect.rb`, `mesh_index_integrity.rb`, loaded only when `active_record-mesh` is, so
neither gem depends on the other). Not built:
auto-placing GLOBAL/LOCAL from the inheritance and FK graph (the `TODO(agent)` in
`schema_statements.rb`).

Spanning-index placement rule (validated; auto-derivable from the inheritance tree + FK graph):
inheritance/partition **root** → `PRIMARY KEY (id) GLOBAL`; FK-target **sub-root with children**
→ `UNIQUE (id) GLOBAL`; FK-target **leaf** → `LOCAL UNIQUE (id)` (cheaper, `ON CONFLICT`-able,
auto-satisfied by the root GLOBAL PK); upgrade a leaf's `UNIQUE` LOCAL → GLOBAL once it gains
time-bucket children.

## Architecture & wiring

The extension is a set of modules `prepend`ed or `include`d onto AR's live PostgreSQL adapter,
dumper and definitions when `ActiveRecord` loads — it does **not** fork or reach into adapter
internals. The wiring is in `lib/active_record/progresql.rb`, through
`ActiveSupport.on_load(:active_record)` rather than the Railtie, so the gem works with plain
ActiveRecord. The Railtie is an empty seam for future Rails-only integration. The modules live in
`lib/active_record/progresql/connection_adapters/` (`index_definition`, `primary_key_definition`
and, under `postgresql/`, `detection`, `schema_statements`, `schema_creation`, `table_definition`,
`schema_dumper`).

### Relationship to sibling projects (composes, does not depend)

- **`active_record-mti`** owns the `inherits:` DSL and the inheritance hierarchy this gem's
  spanning-placement reasons over. It is a **dev dependency only** — progresql's GLOBAL spanning
  also serves declarative partitioning, independent of MTI. The `Gemfile` uses the sibling
  checkout when present.
- **`active_record-mesh`** owns the generic multi-master machinery; `mesh_dialect.rb` registers
  ProgreSQL into it. Test-only sibling checkout.
- **ProgreSQL** (the fork) is the engine. Integration specs need a live build `>=` the
  `progresql-c1` root-first-GLOBAL fix.

## Commands

```bash
bundle install
rake spec                                   # full suite (default rake task)
bundle exec rspec path/to/_spec.rb:42       # single example by line
bundle exec rubocop                          # lint
```

- DDL-generation specs (tagged `:db`) assert emitted SQL and run against any PostgreSQL;
  integration specs (tagged `:progresql`, under `spec/integration/`) execute real `GLOBAL` DDL and
  auto-skip unless `connection.progresql?` is true. `spec_helper.rb` defaults to `PGPORT` 5432,
  which is a retired cluster: run `PGPORT=5433 bundle exec rspec` against the ProgreSQL cluster.
- Runtime: `activerecord >= 7.0`, `pg >= 1.1`, Ruby `>= 3.1`.
- `combustion`, `database_cleaner-active_record` and `simplecov` are declared dev dependencies
  that no spec uses yet.

## Stale template leftovers (scaffolded from `gemplate`)

CI and RuboCop config still reference the `gemplate` template and will mislead you:

- `.github/workflows/ci.yml` runs `bin/gemplate --help` and tests Ruby 2.7–3.3, while the gemspec
  requires `>= 3.1` and there is no `bin/gemplate`.
- `.rubocop.yml` sets `TargetRubyVersion: 2.7` (gemspec says `>= 3.1`) and excludes a
  `lib/gemplate/generator.rb` that does not exist.

Fix these to match this gem when touching CI or lint config; don't treat them as authoritative.
