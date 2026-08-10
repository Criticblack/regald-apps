# Supabase migrations

These files are the reproducible, forward-only database history for the shared
`regald-apps` Supabase project. They were applied to the live project on
2026-08-10 using the safe existing-project adoption described below.

## Required order

1. `20260810180203_baseline_regald_apps_live.sql`
   - Schema-only snapshot of the existing live `public` application schema.
   - Includes tables, constraints, indexes, RLS state, policies, functions,
     triggers, and grants.
   - Contains no application rows, seed data, auth users, keys, or secrets.
2. `20260810180228_harden_blog_authorization.sql`
   - Replaces the historical blog authorization rules with the hardened rules.
   - The baseline must never be deployed by itself without this next migration.
3. `20260810180319_memento_sync_v1.sql`
   - Adds the isolated `memento_data` schema and authenticated public RPCs.
4. `20260810180326_memento_sync_fk_indexes_v1.sql`
   - Adds the covering indexes required by the Memento composite foreign keys.

The two Memento migrations are byte-for-byte copies of the reviewed root SQL
artifacts:

| Migration | SHA-256 |
| --- | --- |
| `20260810180319_memento_sync_v1.sql` | `1A3768B20B905CD2EB66A35616804C16C6CC9B0ACA6E9E111ADBBE489D6C119D` |
| `20260810180326_memento_sync_fk_indexes_v1.sql` | `76D4D7BA6B4DB5EC8BAC39C08956A4AAB7640008276F3229C252802919018567` |

## Existing live project adoption

This repository is the canonical source for the full baseline SQL. A remote
`migration fetch` cannot reconstruct it because the corresponding live history
entry is intentionally a no-op.

The existing live schema was fingerprinted before deployment. Version
`20260810180203` was then recorded through a no-op baseline migration; the SQL
inside the baseline file was deliberately not replayed. The hardening migration
and both Memento migrations were applied only after that entry succeeded.

This avoids temporarily recreating the old, pre-hardening policies. Do not run
the baseline SQL against this existing live project. A remote migration list
must show these same four versions before any future `db push`.

If the checkout is not linked yet, initialize and link it explicitly, then
inspect the remote history before pushing:

```powershell
npx supabase@2.113.0 init
npx supabase@2.113.0 link --project-ref <REGALD_PROJECT_REF>
npx supabase@2.113.0 migration list --linked
npx supabase@2.113.0 db push --dry-run --linked
```

## New or disposable environments

Apply every SQL migration in filename order. Do not expose the private
`memento_data` schema through the Supabase Data API. Clients use only the public
Memento RPCs with a publishable/anon key and the signed-in user's JWT; a
`service_role` key must never be included in a client build.

## Rollback boundary

There is intentionally no destructive down migration. Before clients write to
the shared project, rollback means keeping or restoring the previous client
configuration. Once shared-project writes exist, do not drop Memento tables;
preserve the data and use a reviewed forward fix or restore a verified backup.
