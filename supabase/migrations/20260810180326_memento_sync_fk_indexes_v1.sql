-- Memento cloud sync v1: covering indexes required by the composite foreign keys.
-- Apply after supabase-memento-sync.sql.

BEGIN;

CREATE INDEX IF NOT EXISTS memento_sync_records_owner_source_device_idx
  ON memento_data.memento_sync_records (owner_id, source_device_id);

CREATE INDEX IF NOT EXISTS memento_sync_mutations_owner_device_idx
  ON memento_data.memento_sync_mutations (owner_id, device_id);

CREATE INDEX IF NOT EXISTS memento_sync_mutations_owner_result_change_idx
  ON memento_data.memento_sync_mutations (owner_id, result_change_seq);

CREATE INDEX IF NOT EXISTS memento_sync_changes_owner_source_device_idx
  ON memento_data.memento_sync_changes (owner_id, source_device_id);

CREATE INDEX IF NOT EXISTS memento_sync_changes_owner_mutation_idx
  ON memento_data.memento_sync_changes (owner_id, mutation_id);

COMMIT;
