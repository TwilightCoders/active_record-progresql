# Progresql

## Unreleased

- GLOBAL index operations moved in from claudepilot: `IndexIntegrity` (structure and coverage),
  `GlobalIndexRebuild`, `VanillaSchemaBuilder`, the mesh-wide `MeshIndexIntegrity` sweep (with
  `active_record-mesh`), and the tasks `progresql:index_integrity`,
  `progresql:rebuild_global_index`, `db:vanilla:dump` and `db:vanilla:build`.
- `MeshDialect#prove_schema` runs the vanilla replay proof.
