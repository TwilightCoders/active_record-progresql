# Progresql

## Unreleased

- CI runs the suite on Ruby 3.2, 3.3 and 3.4 against the fork's published image
  (`ghcr.io/twilightcoders/progresql`), and a database spec that cannot reach it fails instead of
  skipping (`ARPG_REQUIRE_PROGRESQL=1`). It replaces the gem template's workflow, which had failed
  on every push. Without the sibling checkout, `active_record-mti` comes from its develop branch.
- GLOBAL index operations moved in from claudepilot: `IndexIntegrity` (structure and coverage),
  `GlobalIndexRebuild`, `VanillaSchemaBuilder`, the mesh-wide `MeshIndexIntegrity` sweep (with
  `active_record-mesh`), and the tasks `progresql:index_integrity`,
  `progresql:rebuild_global_index`, `db:vanilla:dump` and `db:vanilla:build`.
- `MeshDialect#prove_schema` runs the vanilla replay proof.
- A GLOBAL unique constraint (`UNIQUE (id) GLOBAL`) survives dump and load:
  `t.unique_constraint ["id"], name: …, global: true`, and `add_unique_constraint … global: true`.
  Stock ActiveRecord dumped it as a LOCAL constraint on `["id", "tableoid"]`.
