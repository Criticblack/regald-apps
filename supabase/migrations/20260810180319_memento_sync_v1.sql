-- ============================================================================
-- Memento cloud sync v1 for Supabase
-- ============================================================================
-- This migration is deliberately isolated from the Regald Apps blog tables.
-- It creates only the private memento_data schema and four public RPC wrappers.
--
-- Security model:
--   * memento_data must NOT be added to Supabase "Exposed schemas".
--   * mobile/desktop clients use the publishable/anon key plus a user JWT.
--   * the service_role key is a server secret and must never ship in a client.
--   * RPCs derive owner_id from auth.uid(); no RPC accepts an owner/user id.
--   * RPCs are SECURITY INVOKER and every table is protected by owner RLS.
--   * authenticated receives only the private DML needed by the RPCs and EXECUTE
--     on the four public RPCs. anon/PUBLIC cannot invoke them.
--
-- Sync model:
--   * server_version is monotonic per entity (1, 2, ...).
--   * change_seq is monotonic per user and allocated while locking one user row.
--   * memento_sync_changes is append-only; pull pages this durable log.
--   * mutation_id is an idempotency key. A SHA-256 of canonical JSON detects any
--     attempt to reuse an id with different mutation data without copying payloads.
--   * deletes are tombstones. Do not purge records/changes until a separate,
--     device-aware retention design exists.
--
-- The script is safe to rerun. It does not apply itself to a remote project.
-- ============================================================================

BEGIN;

CREATE SCHEMA IF NOT EXISTS memento_data;

REVOKE ALL ON SCHEMA memento_data FROM PUBLIC;
REVOKE ALL ON SCHEMA memento_data FROM anon;
REVOKE ALL ON SCHEMA memento_data FROM authenticated;

-- One locked row per user is the allocator for the user's change cursor.
CREATE TABLE IF NOT EXISTS memento_data.memento_sync_user_state (
  owner_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  current_change_seq BIGINT NOT NULL DEFAULT 0 CHECK (current_change_seq >= 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE IF NOT EXISTS memento_data.memento_sync_devices (
  owner_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  device_id UUID NOT NULL,
  platform TEXT NOT NULL CHECK (platform IN ('android', 'ios', 'desktop')),
  app_version TEXT NOT NULL CHECK (
    char_length(btrim(app_version)) BETWEEN 1 AND 100
  ),
  last_acked_seq BIGINT NOT NULL DEFAULT 0 CHECK (last_acked_seq >= 0),
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  last_seen_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  revoked_at TIMESTAMPTZ,
  PRIMARY KEY (owner_id, device_id),
  CHECK (device_id <> '00000000-0000-0000-0000-000000000000'::UUID)
);

CREATE INDEX IF NOT EXISTS memento_sync_devices_owner_ack_idx
  ON memento_data.memento_sync_devices (owner_id, last_acked_seq);

-- Current canonical state, including tombstones.
CREATE TABLE IF NOT EXISTS memento_data.memento_sync_records (
  owner_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  entity_type TEXT NOT NULL CHECK (
    char_length(btrim(entity_type)) BETWEEN 1 AND 64
  ),
  entity_id TEXT NOT NULL CHECK (
    char_length(btrim(entity_id)) BETWEEN 1 AND 512
  ),
  server_version BIGINT NOT NULL CHECK (server_version > 0),
  change_seq BIGINT NOT NULL CHECK (change_seq > 0),
  schema_version INTEGER NOT NULL CHECK (schema_version > 0),
  client_updated_at BIGINT NOT NULL CHECK (client_updated_at >= 0),
  is_deleted BOOLEAN NOT NULL DEFAULT false,
  payload JSONB NOT NULL DEFAULT '{}'::JSONB CHECK (jsonb_typeof(payload) = 'object'),
  source_device_id UUID NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (owner_id, entity_type, entity_id),
  UNIQUE (owner_id, change_seq),
  FOREIGN KEY (owner_id, source_device_id)
    REFERENCES memento_data.memento_sync_devices(owner_id, device_id)
    ON DELETE NO ACTION DEFERRABLE INITIALLY DEFERRED
);

CREATE INDEX IF NOT EXISTS memento_sync_records_owner_change_idx
  ON memento_data.memento_sync_records (owner_id, change_seq);

-- Completed idempotency receipts. Rows are inserted only after the outcome and
-- canonical result are known, in the same transaction as an applied change.
CREATE TABLE IF NOT EXISTS memento_data.memento_sync_mutations (
  owner_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  mutation_id UUID NOT NULL,
  device_id UUID NOT NULL,
  request_hash TEXT NOT NULL CHECK (char_length(request_hash) = 64),
  status TEXT NOT NULL CHECK (status IN ('applied', 'conflict')),
  result_change_seq BIGINT NOT NULL CHECK (result_change_seq > 0),
  completed_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (owner_id, mutation_id),
  FOREIGN KEY (owner_id, device_id)
    REFERENCES memento_data.memento_sync_devices(owner_id, device_id)
    ON DELETE NO ACTION DEFERRABLE INITIALLY DEFERRED,
  CHECK (mutation_id <> '00000000-0000-0000-0000-000000000000'::UUID)
);

CREATE INDEX IF NOT EXISTS memento_sync_mutations_owner_completed_idx
  ON memento_data.memento_sync_mutations (owner_id, completed_at);

-- Durable append-only log used by pull. It stores a full record snapshot so a
-- slow device can safely replay every sequence in order.
CREATE TABLE IF NOT EXISTS memento_data.memento_sync_changes (
  owner_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  change_seq BIGINT NOT NULL CHECK (change_seq > 0),
  entity_type TEXT NOT NULL CHECK (
    char_length(btrim(entity_type)) BETWEEN 1 AND 64
  ),
  entity_id TEXT NOT NULL CHECK (
    char_length(btrim(entity_id)) BETWEEN 1 AND 512
  ),
  server_version BIGINT NOT NULL CHECK (server_version > 0),
  schema_version INTEGER NOT NULL CHECK (schema_version > 0),
  client_updated_at BIGINT NOT NULL CHECK (client_updated_at >= 0),
  is_deleted BOOLEAN NOT NULL DEFAULT false,
  payload JSONB NOT NULL DEFAULT '{}'::JSONB CHECK (jsonb_typeof(payload) = 'object'),
  source_device_id UUID NOT NULL,
  mutation_id UUID NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (owner_id, change_seq),
  UNIQUE (owner_id, entity_type, entity_id, server_version),
  FOREIGN KEY (owner_id, source_device_id)
    REFERENCES memento_data.memento_sync_devices(owner_id, device_id)
    ON DELETE NO ACTION DEFERRABLE INITIALLY DEFERRED,
  FOREIGN KEY (owner_id, mutation_id)
    REFERENCES memento_data.memento_sync_mutations(owner_id, mutation_id)
    ON DELETE NO ACTION DEFERRABLE INITIALLY DEFERRED
);

CREATE INDEX IF NOT EXISTS memento_sync_changes_owner_entity_idx
  ON memento_data.memento_sync_changes (owner_id, entity_type, entity_id, change_seq);

-- Receipts point to the immutable snapshot they originally returned. The reverse
-- FK is deferred because an applied mutation inserts its receipt before its change,
-- while changes also reference their originating receipt.
ALTER TABLE memento_data.memento_sync_mutations
  DROP CONSTRAINT IF EXISTS memento_sync_mutations_result_change_fk;
ALTER TABLE memento_data.memento_sync_mutations
  ADD CONSTRAINT memento_sync_mutations_result_change_fk
  FOREIGN KEY (owner_id, result_change_seq)
  REFERENCES memento_data.memento_sync_changes(owner_id, change_seq)
  ON DELETE NO ACTION DEFERRABLE INITIALLY DEFERRED;

COMMENT ON SCHEMA memento_data IS
  'Private Memento sync data. Keep this schema out of Supabase Exposed schemas.';
COMMENT ON TABLE memento_data.memento_sync_user_state IS
  'Per-user transactional allocator for monotonic Memento change_seq values.';
COMMENT ON TABLE memento_data.memento_sync_devices IS
  'Registered Memento clients and their monotonic acknowledged cursors.';
COMMENT ON COLUMN memento_data.memento_sync_devices.revoked_at IS
  'Set only by trusted server/admin tooling; a revoked device cannot push or pull.';
COMMENT ON TABLE memento_data.memento_sync_records IS
  'Latest canonical state per Memento entity, including deletion tombstones.';
COMMENT ON TABLE memento_data.memento_sync_mutations IS
  'Compact SHA-256 idempotency receipts referencing their original change snapshot.';
COMMENT ON TABLE memento_data.memento_sync_changes IS
  'Append-only per-user sync log consumed strictly after a change_seq cursor.';

-- --------------------------------------------------------------------------
-- Defense-in-depth triggers
-- --------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION memento_data.memento_sync_validate_record_revision()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.server_version <> 1 THEN
      RAISE EXCEPTION 'new sync records must start at server_version 1'
        USING ERRCODE = '23514';
    END IF;
  ELSE
    IF NEW.owner_id IS DISTINCT FROM OLD.owner_id
       OR NEW.entity_type IS DISTINCT FROM OLD.entity_type
       OR NEW.entity_id IS DISTINCT FROM OLD.entity_id THEN
      RAISE EXCEPTION 'sync record identity is immutable'
        USING ERRCODE = '23514';
    END IF;

    IF NEW.server_version <> OLD.server_version + 1 THEN
      RAISE EXCEPTION 'server_version must increment by exactly one'
        USING ERRCODE = '23514';
    END IF;

    IF NEW.change_seq <= OLD.change_seq THEN
      RAISE EXCEPTION 'change_seq must increase on every record update'
        USING ERRCODE = '23514';
    END IF;
  END IF;

  NEW.updated_at := pg_catalog.clock_timestamp();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS memento_sync_records_revision_guard
  ON memento_data.memento_sync_records;
CREATE TRIGGER memento_sync_records_revision_guard
BEFORE INSERT OR UPDATE ON memento_data.memento_sync_records
FOR EACH ROW EXECUTE FUNCTION memento_data.memento_sync_validate_record_revision();

CREATE OR REPLACE FUNCTION memento_data.memento_sync_reject_change_rewrite()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'memento_sync_changes is append-only'
    USING ERRCODE = '55000';
END;
$$;

-- Pilot payload gate. Keeping this validation on the server prevents one malformed/unsupported
-- change from becoming an undecryptable cursor barrier for every client on the account.
CREATE OR REPLACE FUNCTION memento_data.memento_sync_validate_payload_v1(
  p_entity_type TEXT,
  p_entity_id TEXT,
  p_schema_version INTEGER,
  p_client_updated_at BIGINT,
  p_is_deleted BOOLEAN,
  p_payload JSONB
)
RETURNS VOID
LANGUAGE plpgsql
IMMUTABLE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_nullable_type TEXT;
BEGIN
  IF p_schema_version IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'unsupported schema_version; expected 1' USING ERRCODE = '22023';
  END IF;
  IF p_payload IS NULL OR pg_catalog.jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'payload must be a JSON object' USING ERRCODE = '22023';
  END IF;

  IF p_entity_type = 'note' THEN
    IF (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_object_keys(p_payload)) <> 9
       OR pg_catalog.jsonb_typeof(p_payload -> 'payload_version') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload -> 'entity_id') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(p_payload -> 'title') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(p_payload -> 'content') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(p_payload -> 'created_at_millis') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload -> 'updated_at_millis') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload -> 'status') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(p_payload -> 'is_deleted') IS DISTINCT FROM 'boolean' THEN
      RAISE EXCEPTION 'invalid note payload shape' USING ERRCODE = '22023';
    END IF;
    v_nullable_type := pg_catalog.jsonb_typeof(p_payload -> 'folder_id');
    IF v_nullable_type IS NULL OR v_nullable_type NOT IN ('null', 'string') THEN
      RAISE EXCEPTION 'invalid note folder_id' USING ERRCODE = '22023';
    END IF;
    IF (p_payload ->> 'payload_version')::INTEGER IS DISTINCT FROM 1
       OR (p_payload ->> 'entity_id') IS DISTINCT FROM p_entity_id
       OR (p_payload ->> 'updated_at_millis')::BIGINT IS DISTINCT FROM p_client_updated_at
       OR (p_payload ->> 'is_deleted')::BOOLEAN IS DISTINCT FROM p_is_deleted
       OR (p_payload ->> 'created_at_millis')::BIGINT < 0
       OR (p_payload ->> 'status') NOT IN ('todo', 'in_progress', 'done') THEN
      RAISE EXCEPTION 'note payload does not match its envelope' USING ERRCODE = '22023';
    END IF;
    IF v_nullable_type = 'string' AND (
      pg_catalog.char_length(pg_catalog.btrim(p_payload ->> 'folder_id')) NOT BETWEEN 1 AND 512
    ) THEN
      RAISE EXCEPTION 'invalid note folder_id' USING ERRCODE = '22023';
    END IF;

  ELSIF p_entity_type = 'note_folder' THEN
    IF (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_object_keys(p_payload)) <> 9
       OR pg_catalog.jsonb_typeof(p_payload -> 'payload_version') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload -> 'entity_id') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(p_payload -> 'name') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(p_payload -> 'created_at_millis') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload -> 'is_kanban') IS DISTINCT FROM 'boolean'
       OR pg_catalog.jsonb_typeof(p_payload -> 'updated_at_millis') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload -> 'is_deleted') IS DISTINCT FROM 'boolean'
       OR pg_catalog.jsonb_typeof(p_payload -> 'is_pinned') IS DISTINCT FROM 'boolean' THEN
      RAISE EXCEPTION 'invalid note_folder payload shape' USING ERRCODE = '22023';
    END IF;
    v_nullable_type := pg_catalog.jsonb_typeof(p_payload -> 'color_hex');
    IF v_nullable_type IS NULL OR v_nullable_type NOT IN ('null', 'string') THEN
      RAISE EXCEPTION 'invalid note_folder color_hex' USING ERRCODE = '22023';
    END IF;
    IF (p_payload ->> 'payload_version')::INTEGER IS DISTINCT FROM 1
       OR (p_payload ->> 'entity_id') IS DISTINCT FROM p_entity_id
       OR (p_payload ->> 'updated_at_millis')::BIGINT IS DISTINCT FROM p_client_updated_at
       OR (p_payload ->> 'is_deleted')::BOOLEAN IS DISTINCT FROM p_is_deleted
       OR (p_payload ->> 'created_at_millis')::BIGINT < 0 THEN
      RAISE EXCEPTION 'note_folder payload does not match its envelope' USING ERRCODE = '22023';
    END IF;
    IF v_nullable_type = 'string' AND (p_payload ->> 'color_hex') !~ '^[0-9A-F]{6}$' THEN
      RAISE EXCEPTION 'invalid note_folder color_hex' USING ERRCODE = '22023';
    END IF;

  ELSE
    RAISE EXCEPTION 'entity_type is not enabled in the Notes pilot' USING ERRCODE = '22023';
  END IF;
END;
$$;

DROP TRIGGER IF EXISTS memento_sync_changes_append_only_guard
  ON memento_data.memento_sync_changes;
-- Direct DELETE is denied by privileges/RLS. The trigger guards rewrites only so
-- auth.users ON DELETE CASCADE can still remove all data for a deleted account.
CREATE TRIGGER memento_sync_changes_append_only_guard
BEFORE UPDATE ON memento_data.memento_sync_changes
FOR EACH ROW EXECUTE FUNCTION memento_data.memento_sync_reject_change_rewrite();

-- --------------------------------------------------------------------------
-- Row Level Security: every operation is scoped to the JWT's auth.uid().
-- --------------------------------------------------------------------------

ALTER TABLE memento_data.memento_sync_user_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE memento_data.memento_sync_user_state FORCE ROW LEVEL SECURITY;
ALTER TABLE memento_data.memento_sync_devices ENABLE ROW LEVEL SECURITY;
ALTER TABLE memento_data.memento_sync_devices FORCE ROW LEVEL SECURITY;
ALTER TABLE memento_data.memento_sync_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE memento_data.memento_sync_records FORCE ROW LEVEL SECURITY;
ALTER TABLE memento_data.memento_sync_mutations ENABLE ROW LEVEL SECURITY;
ALTER TABLE memento_data.memento_sync_mutations FORCE ROW LEVEL SECURITY;
ALTER TABLE memento_data.memento_sync_changes ENABLE ROW LEVEL SECURITY;
ALTER TABLE memento_data.memento_sync_changes FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS memento_sync_user_state_select
  ON memento_data.memento_sync_user_state;
CREATE POLICY memento_sync_user_state_select
  ON memento_data.memento_sync_user_state
  FOR SELECT TO authenticated
  USING (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_user_state_insert
  ON memento_data.memento_sync_user_state;
CREATE POLICY memento_sync_user_state_insert
  ON memento_data.memento_sync_user_state
  FOR INSERT TO authenticated
  WITH CHECK (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_user_state_update
  ON memento_data.memento_sync_user_state;
CREATE POLICY memento_sync_user_state_update
  ON memento_data.memento_sync_user_state
  FOR UPDATE TO authenticated
  USING (owner_id = (SELECT auth.uid()))
  WITH CHECK (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_devices_select
  ON memento_data.memento_sync_devices;
CREATE POLICY memento_sync_devices_select
  ON memento_data.memento_sync_devices
  FOR SELECT TO authenticated
  USING (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_devices_insert
  ON memento_data.memento_sync_devices;
CREATE POLICY memento_sync_devices_insert
  ON memento_data.memento_sync_devices
  FOR INSERT TO authenticated
  WITH CHECK (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_devices_update
  ON memento_data.memento_sync_devices;
CREATE POLICY memento_sync_devices_update
  ON memento_data.memento_sync_devices
  FOR UPDATE TO authenticated
  USING (owner_id = (SELECT auth.uid()))
  WITH CHECK (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_records_select
  ON memento_data.memento_sync_records;
CREATE POLICY memento_sync_records_select
  ON memento_data.memento_sync_records
  FOR SELECT TO authenticated
  USING (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_records_insert
  ON memento_data.memento_sync_records;
CREATE POLICY memento_sync_records_insert
  ON memento_data.memento_sync_records
  FOR INSERT TO authenticated
  WITH CHECK (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_records_update
  ON memento_data.memento_sync_records;
CREATE POLICY memento_sync_records_update
  ON memento_data.memento_sync_records
  FOR UPDATE TO authenticated
  USING (owner_id = (SELECT auth.uid()))
  WITH CHECK (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_mutations_select
  ON memento_data.memento_sync_mutations;
CREATE POLICY memento_sync_mutations_select
  ON memento_data.memento_sync_mutations
  FOR SELECT TO authenticated
  USING (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_mutations_insert
  ON memento_data.memento_sync_mutations;
CREATE POLICY memento_sync_mutations_insert
  ON memento_data.memento_sync_mutations
  FOR INSERT TO authenticated
  WITH CHECK (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_changes_select
  ON memento_data.memento_sync_changes;
CREATE POLICY memento_sync_changes_select
  ON memento_data.memento_sync_changes
  FOR SELECT TO authenticated
  USING (owner_id = (SELECT auth.uid()));

DROP POLICY IF EXISTS memento_sync_changes_insert
  ON memento_data.memento_sync_changes;
CREATE POLICY memento_sync_changes_insert
  ON memento_data.memento_sync_changes
  FOR INSERT TO authenticated
  WITH CHECK (owner_id = (SELECT auth.uid()));

-- --------------------------------------------------------------------------
-- RPC: register/update a device
-- Request: {"protocol_version":1,"device":{"device_id":"uuid",
--           "platform":"android|ios|desktop","app_version":"..."}}
-- --------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.memento_register_device_v1(p_request JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_owner_id UUID := auth.uid();
  v_protocol INTEGER;
  v_device JSONB;
  v_device_id UUID;
  v_platform TEXT;
  v_app_version TEXT;
  v_existing_platform TEXT;
  v_stored_platform TEXT;
  v_stored_app_version TEXT;
  v_revoked_at TIMESTAMPTZ;
BEGIN
  IF v_owner_id IS NULL THEN
    RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
  END IF;

  IF p_request IS NULL OR pg_catalog.jsonb_typeof(p_request) <> 'object' THEN
    RAISE EXCEPTION 'p_request must be a JSON object' USING ERRCODE = '22023';
  END IF;
  IF pg_catalog.pg_column_size(p_request) > 4194304 THEN
    RAISE EXCEPTION 'p_request exceeds the 4 MiB limit' USING ERRCODE = '22023';
  END IF;

  v_protocol := (p_request ->> 'protocol_version')::INTEGER;
  IF v_protocol IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'unsupported protocol_version; expected 1' USING ERRCODE = '22023';
  END IF;

  v_device := p_request -> 'device';
  IF v_device IS NULL OR pg_catalog.jsonb_typeof(v_device) <> 'object' THEN
    RAISE EXCEPTION 'device must be a JSON object' USING ERRCODE = '22023';
  END IF;

  v_device_id := (v_device ->> 'device_id')::UUID;
  v_platform := v_device ->> 'platform';
  v_app_version := v_device ->> 'app_version';

  IF v_device_id IS NULL
     OR v_device_id = '00000000-0000-0000-0000-000000000000'::UUID
     OR (v_device ->> 'device_id') IS DISTINCT FROM v_device_id::TEXT THEN
    RAISE EXCEPTION 'device_id must be a non-zero lowercase canonical UUID'
      USING ERRCODE = '22023';
  END IF;
  IF v_platform IS NULL OR v_platform NOT IN ('android', 'ios', 'desktop') THEN
    RAISE EXCEPTION 'unsupported device platform' USING ERRCODE = '22023';
  END IF;
  IF v_app_version IS NULL
     OR pg_catalog.char_length(pg_catalog.btrim(v_app_version)) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'app_version must contain 1 to 100 characters'
      USING ERRCODE = '22023';
  END IF;

  -- All RPCs acquire locks in this order: user state, then device. Keeping one
  -- global order prevents register/push/ack calls from deadlocking each other.
  INSERT INTO memento_data.memento_sync_user_state AS s (owner_id)
  VALUES (v_owner_id)
  ON CONFLICT (owner_id) DO NOTHING;
  PERFORM 1
    FROM memento_data.memento_sync_user_state AS s
   WHERE s.owner_id = v_owner_id
   FOR UPDATE;

  SELECT d.platform
    INTO v_existing_platform
    FROM memento_data.memento_sync_devices AS d
   WHERE d.owner_id = v_owner_id AND d.device_id = v_device_id;

  IF FOUND AND v_existing_platform IS DISTINCT FROM v_platform THEN
    RAISE EXCEPTION 'a registered device cannot change platform'
      USING ERRCODE = '22023';
  END IF;

  INSERT INTO memento_data.memento_sync_devices AS d (
    owner_id, device_id, platform, app_version
  )
  VALUES (v_owner_id, v_device_id, v_platform, v_app_version)
  ON CONFLICT (owner_id, device_id) DO UPDATE SET
    app_version = EXCLUDED.app_version,
    updated_at = pg_catalog.clock_timestamp(),
    last_seen_at = pg_catalog.clock_timestamp()
  RETURNING d.platform, d.app_version, d.revoked_at
       INTO v_stored_platform, v_stored_app_version, v_revoked_at;

  -- The user-state lock serializes concurrent registration attempts, and this
  -- postcondition also makes a future change to the UPSERT fail closed.
  IF v_stored_platform IS DISTINCT FROM v_platform THEN
    RAISE EXCEPTION 'a registered device cannot change platform'
      USING ERRCODE = '22023';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'protocol_version', 1,
    'device', pg_catalog.jsonb_build_object(
      'device_id', v_device_id,
      'platform', v_stored_platform,
      'app_version', v_stored_app_version
    ),
    'status', CASE WHEN v_revoked_at IS NULL THEN 'active' ELSE 'revoked' END
  );
END;
$$;

-- --------------------------------------------------------------------------
-- RPC: idempotent optimistic-concurrency push
-- Each mutation contains mutation_id, device_id, entity_type, entity_id,
-- base_version, schema_version, client_updated_at, is_deleted and payload.
-- A create uses base_version=0; an update/tombstone uses the last server_version.
-- --------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.memento_sync_push_v1(p_request JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_owner_id UUID := auth.uid();
  v_protocol INTEGER;
  v_device JSONB;
  v_device_id UUID;
  v_platform TEXT;
  v_app_version TEXT;
  v_stored_platform TEXT;
  v_revoked_at TIMESTAMPTZ;
  v_mutations JSONB;
  v_mutation_count INTEGER;
  v_distinct_mutation_count INTEGER;
  v_mutation JSONB;
  v_mutation_id UUID;
  v_mutation_device_id UUID;
  v_entity_type TEXT;
  v_entity_id TEXT;
  v_base_version BIGINT;
  v_schema_version INTEGER;
  v_client_updated_at BIGINT;
  v_is_deleted BOOLEAN;
  v_payload JSONB;
  v_request_hash TEXT;
  v_receipt memento_data.memento_sync_mutations%ROWTYPE;
  v_record memento_data.memento_sync_records%ROWTYPE;
  v_record_exists BOOLEAN;
  v_record_json JSONB;
  v_status TEXT;
  v_current_change_seq BIGINT;
  v_new_server_version BIGINT;
  v_results JSONB := '[]'::JSONB;
BEGIN
  IF v_owner_id IS NULL THEN
    RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
  END IF;
  IF p_request IS NULL OR pg_catalog.jsonb_typeof(p_request) <> 'object' THEN
    RAISE EXCEPTION 'p_request must be a JSON object' USING ERRCODE = '22023';
  END IF;
  IF pg_catalog.pg_column_size(p_request) > 4194304 THEN
    RAISE EXCEPTION 'p_request exceeds the 4 MiB limit' USING ERRCODE = '22023';
  END IF;

  v_protocol := (p_request ->> 'protocol_version')::INTEGER;
  IF v_protocol IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'unsupported protocol_version; expected 1' USING ERRCODE = '22023';
  END IF;

  v_device := p_request -> 'device';
  IF v_device IS NULL OR pg_catalog.jsonb_typeof(v_device) <> 'object' THEN
    RAISE EXCEPTION 'device must be a JSON object' USING ERRCODE = '22023';
  END IF;
  v_device_id := (v_device ->> 'device_id')::UUID;
  v_platform := v_device ->> 'platform';
  v_app_version := v_device ->> 'app_version';
  IF v_device_id IS NULL
     OR v_device_id = '00000000-0000-0000-0000-000000000000'::UUID
     OR (v_device ->> 'device_id') IS DISTINCT FROM v_device_id::TEXT
     OR v_platform IS NULL
     OR v_platform NOT IN ('android', 'ios', 'desktop')
     OR v_app_version IS NULL
     OR pg_catalog.char_length(pg_catalog.btrim(v_app_version)) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'invalid device descriptor' USING ERRCODE = '22023';
  END IF;

  INSERT INTO memento_data.memento_sync_user_state AS s (owner_id)
  VALUES (v_owner_id)
  ON CONFLICT (owner_id) DO NOTHING;

  -- Lock order is always user state -> device. This row also serializes all
  -- writers for the user and reserves a gap-free change cursor.
  SELECT s.current_change_seq
    INTO v_current_change_seq
    FROM memento_data.memento_sync_user_state AS s
   WHERE s.owner_id = v_owner_id
   FOR UPDATE;

  SELECT d.platform, d.revoked_at
    INTO v_stored_platform, v_revoked_at
    FROM memento_data.memento_sync_devices AS d
   WHERE d.owner_id = v_owner_id AND d.device_id = v_device_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'device is not registered' USING ERRCODE = '42501';
  END IF;
  IF v_stored_platform IS DISTINCT FROM v_platform THEN
    RAISE EXCEPTION 'device platform does not match registration'
      USING ERRCODE = '22023';
  END IF;
  IF v_revoked_at IS NOT NULL THEN
    RAISE EXCEPTION 'device is revoked' USING ERRCODE = '42501';
  END IF;

  v_mutations := p_request -> 'mutations';
  IF v_mutations IS NULL OR pg_catalog.jsonb_typeof(v_mutations) <> 'array' THEN
    RAISE EXCEPTION 'mutations must be a JSON array' USING ERRCODE = '22023';
  END IF;
  v_mutation_count := pg_catalog.jsonb_array_length(v_mutations);
  IF v_mutation_count NOT BETWEEN 1 AND 15 THEN
    RAISE EXCEPTION 'a push must contain between 1 and 15 mutations'
      USING ERRCODE = '22023';
  END IF;

  SELECT pg_catalog.count(DISTINCT e.value ->> 'mutation_id')::INTEGER
    INTO v_distinct_mutation_count
    FROM pg_catalog.jsonb_array_elements(v_mutations) AS e(value);
  IF v_distinct_mutation_count IS DISTINCT FROM v_mutation_count THEN
    RAISE EXCEPTION 'mutation_id values must be present and unique within a push'
      USING ERRCODE = '22023';
  END IF;

  FOR v_mutation IN
    SELECT e.value
      FROM pg_catalog.jsonb_array_elements(v_mutations) WITH ORDINALITY AS e(value, ordinal)
     ORDER BY e.ordinal
  LOOP
    IF pg_catalog.jsonb_typeof(v_mutation) <> 'object' THEN
      RAISE EXCEPTION 'every mutation must be a JSON object' USING ERRCODE = '22023';
    END IF;

    v_mutation_id := (v_mutation ->> 'mutation_id')::UUID;
    v_mutation_device_id := (v_mutation ->> 'device_id')::UUID;
    v_entity_type := v_mutation ->> 'entity_type';
    v_entity_id := v_mutation ->> 'entity_id';
    v_base_version := (v_mutation ->> 'base_version')::BIGINT;
    v_schema_version := (v_mutation ->> 'schema_version')::INTEGER;
    v_client_updated_at := (v_mutation ->> 'client_updated_at')::BIGINT;
    v_is_deleted := (v_mutation ->> 'is_deleted')::BOOLEAN;
    v_payload := v_mutation -> 'payload';

    IF v_mutation_id IS NULL
       OR v_mutation_id = '00000000-0000-0000-0000-000000000000'::UUID
       OR (v_mutation ->> 'mutation_id') IS DISTINCT FROM v_mutation_id::TEXT THEN
      RAISE EXCEPTION 'mutation_id must be a non-zero lowercase canonical UUID'
        USING ERRCODE = '22023';
    END IF;
    IF v_mutation_device_id IS DISTINCT FROM v_device_id
       OR (v_mutation ->> 'device_id') IS DISTINCT FROM v_mutation_device_id::TEXT THEN
      RAISE EXCEPTION 'mutation device_id does not match push device_id'
        USING ERRCODE = '22023';
    END IF;
    IF v_entity_type IS NULL OR v_entity_type NOT IN ('note', 'note_folder') THEN
      RAISE EXCEPTION 'unsupported entity_type: %', v_entity_type
        USING ERRCODE = '22023';
    END IF;
    IF v_entity_id IS NULL
       OR pg_catalog.char_length(pg_catalog.btrim(v_entity_id)) NOT BETWEEN 1 AND 512 THEN
      RAISE EXCEPTION 'entity_id must contain 1 to 512 characters'
        USING ERRCODE = '22023';
    END IF;
    IF v_base_version IS NULL OR v_base_version < 0 THEN
      RAISE EXCEPTION 'base_version must be non-negative' USING ERRCODE = '22023';
    END IF;
    IF v_schema_version IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'unsupported schema_version; expected 1' USING ERRCODE = '22023';
    END IF;
    IF v_client_updated_at IS NULL OR v_client_updated_at < 0 THEN
      RAISE EXCEPTION 'client_updated_at must be non-negative' USING ERRCODE = '22023';
    END IF;
    IF v_is_deleted IS NULL THEN
      RAISE EXCEPTION 'is_deleted is required' USING ERRCODE = '22023';
    END IF;
    IF v_payload IS NULL OR pg_catalog.jsonb_typeof(v_payload) <> 'object' THEN
      RAISE EXCEPTION 'payload must be a JSON object' USING ERRCODE = '22023';
    END IF;
    -- Match the client's serialized UTF-8 limit instead of PostgreSQL's binary JSONB size.
    IF pg_catalog.octet_length(v_payload::TEXT) > 262144 THEN
      RAISE EXCEPTION 'mutation payload exceeds the 256 KiB limit'
        USING ERRCODE = '22023';
    END IF;
    PERFORM memento_data.memento_sync_validate_payload_v1(
      v_entity_type,
      v_entity_id,
      v_schema_version,
      v_client_updated_at,
      v_is_deleted,
      v_payload
    );

    v_request_hash := pg_catalog.encode(
      pg_catalog.sha256(pg_catalog.convert_to(v_mutation::TEXT, 'UTF8')),
      'hex'
    );

    SELECT m.*
      INTO v_receipt
      FROM memento_data.memento_sync_mutations AS m
     WHERE m.owner_id = v_owner_id AND m.mutation_id = v_mutation_id;

    IF FOUND THEN
      IF v_receipt.request_hash IS DISTINCT FROM v_request_hash THEN
        RAISE EXCEPTION 'mutation_id was already used with a different request'
          USING ERRCODE = '22023';
      END IF;

      IF v_receipt.status = 'conflict' THEN
        -- A conflict receipt proves this mutation was never applied, but its original
        -- snapshot may now be stale after this client pulled newer changes. Return the
        -- current canonical entity so the client can safely rebase without a hot loop.
        SELECT pg_catalog.jsonb_build_object(
            'entity_type', r.entity_type,
            'entity_id', r.entity_id,
            'server_version', r.server_version,
            'change_seq', r.change_seq,
            'schema_version', r.schema_version,
            'client_updated_at', r.client_updated_at,
            'is_deleted', r.is_deleted,
            'payload', r.payload
          )
          INTO v_record_json
          FROM memento_data.memento_sync_changes AS original
          JOIN memento_data.memento_sync_records AS r
            ON r.owner_id = original.owner_id
           AND r.entity_type = original.entity_type
           AND r.entity_id = original.entity_id
         WHERE original.owner_id = v_owner_id
           AND original.change_seq = v_receipt.result_change_seq;
      ELSE
        -- An applied retry returns the exact immutable snapshot created by that mutation.
        SELECT pg_catalog.jsonb_build_object(
            'entity_type', c.entity_type,
            'entity_id', c.entity_id,
            'server_version', c.server_version,
            'change_seq', c.change_seq,
            'schema_version', c.schema_version,
            'client_updated_at', c.client_updated_at,
            'is_deleted', c.is_deleted,
            'payload', c.payload
          )
          INTO v_record_json
          FROM memento_data.memento_sync_changes AS c
         WHERE c.owner_id = v_owner_id
           AND c.change_seq = v_receipt.result_change_seq;
      END IF;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'mutation receipt references missing canonical history'
          USING ERRCODE = '55000';
      END IF;
      v_results := v_results || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'mutation_id', v_mutation_id,
          'status', v_receipt.status,
          'record', v_record_json
        )
      );
      CONTINUE;
    END IF;

    SELECT r.*
      INTO v_record
      FROM memento_data.memento_sync_records AS r
     WHERE r.owner_id = v_owner_id
       AND r.entity_type = v_entity_type
       AND r.entity_id = v_entity_id
     FOR UPDATE;
    v_record_exists := FOUND;

    IF v_record_exists AND v_record.server_version IS DISTINCT FROM v_base_version THEN
      v_status := 'conflict';
      v_record_json := pg_catalog.jsonb_build_object(
        'entity_type', v_record.entity_type,
        'entity_id', v_record.entity_id,
        'server_version', v_record.server_version,
        'change_seq', v_record.change_seq,
        'schema_version', v_record.schema_version,
        'client_updated_at', v_record.client_updated_at,
        'is_deleted', v_record.is_deleted,
        'payload', v_record.payload
      );

      INSERT INTO memento_data.memento_sync_mutations (
        owner_id, mutation_id, device_id, request_hash, status,
        result_change_seq
      ) VALUES (
        v_owner_id, v_mutation_id, v_device_id, v_request_hash,
        v_status, v_record.change_seq
      );
    ELSE
      IF NOT v_record_exists AND v_base_version <> 0 THEN
        -- A valid client cannot reach this after tombstones are retained. There is
        -- no canonical record that could satisfy the protocol's conflict result.
        RAISE EXCEPTION 'base_version is positive but the canonical record does not exist'
          USING ERRCODE = '22023';
      END IF;

      v_status := 'applied';
      v_current_change_seq := v_current_change_seq + 1;
      v_new_server_version := CASE
        WHEN v_record_exists THEN v_record.server_version + 1
        ELSE 1
      END;

      IF v_record_exists THEN
        UPDATE memento_data.memento_sync_records AS r SET
          server_version = v_new_server_version,
          change_seq = v_current_change_seq,
          schema_version = v_schema_version,
          client_updated_at = v_client_updated_at,
          is_deleted = v_is_deleted,
          payload = v_payload,
          source_device_id = v_device_id
        WHERE r.owner_id = v_owner_id
          AND r.entity_type = v_entity_type
          AND r.entity_id = v_entity_id
        RETURNING r.* INTO v_record;
      ELSE
        INSERT INTO memento_data.memento_sync_records AS r (
          owner_id, entity_type, entity_id, server_version, change_seq,
          schema_version, client_updated_at, is_deleted, payload, source_device_id
        ) VALUES (
          v_owner_id, v_entity_type, v_entity_id, v_new_server_version,
          v_current_change_seq, v_schema_version, v_client_updated_at,
          v_is_deleted, v_payload, v_device_id
        )
        RETURNING r.* INTO v_record;
      END IF;

      v_record_json := pg_catalog.jsonb_build_object(
        'entity_type', v_record.entity_type,
        'entity_id', v_record.entity_id,
        'server_version', v_record.server_version,
        'change_seq', v_record.change_seq,
        'schema_version', v_record.schema_version,
        'client_updated_at', v_record.client_updated_at,
        'is_deleted', v_record.is_deleted,
        'payload', v_record.payload
      );

      INSERT INTO memento_data.memento_sync_mutations (
        owner_id, mutation_id, device_id, request_hash, status,
        result_change_seq
      ) VALUES (
        v_owner_id, v_mutation_id, v_device_id, v_request_hash,
        v_status, v_record.change_seq
      );

      INSERT INTO memento_data.memento_sync_changes (
        owner_id, change_seq, entity_type, entity_id, server_version,
        schema_version, client_updated_at, is_deleted, payload,
        source_device_id, mutation_id
      ) VALUES (
        v_owner_id, v_record.change_seq, v_record.entity_type, v_record.entity_id,
        v_record.server_version, v_record.schema_version, v_record.client_updated_at,
        v_record.is_deleted, v_record.payload, v_device_id, v_mutation_id
      );
    END IF;

    v_results := v_results || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'mutation_id', v_mutation_id,
        'status', v_status,
        'record', v_record_json
      )
    );
  END LOOP;

  UPDATE memento_data.memento_sync_user_state AS s SET
    current_change_seq = v_current_change_seq,
    updated_at = pg_catalog.clock_timestamp()
  WHERE s.owner_id = v_owner_id;

  UPDATE memento_data.memento_sync_devices AS d SET
    app_version = v_app_version,
    updated_at = pg_catalog.clock_timestamp(),
    last_seen_at = pg_catalog.clock_timestamp()
  WHERE d.owner_id = v_owner_id AND d.device_id = v_device_id;

  RETURN pg_catalog.jsonb_build_object(
    'protocol_version', 1,
    'results', v_results
  );
END;
$$;

-- --------------------------------------------------------------------------
-- RPC: pull append-only changes strictly after an exclusive cursor
-- --------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.memento_sync_pull_v1(p_request JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_owner_id UUID := auth.uid();
  v_protocol INTEGER;
  v_device JSONB;
  v_device_id UUID;
  v_platform TEXT;
  v_app_version TEXT;
  v_stored_platform TEXT;
  v_revoked_at TIMESTAMPTZ;
  v_after BIGINT;
  v_limit INTEGER;
  v_current_change_seq BIGINT;
  v_next BIGINT;
  v_records JSONB;
  v_has_more BOOLEAN := false;
BEGIN
  IF v_owner_id IS NULL THEN
    RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
  END IF;
  IF p_request IS NULL OR pg_catalog.jsonb_typeof(p_request) <> 'object' THEN
    RAISE EXCEPTION 'p_request must be a JSON object' USING ERRCODE = '22023';
  END IF;
  IF pg_catalog.pg_column_size(p_request) > 4194304 THEN
    RAISE EXCEPTION 'p_request exceeds the 4 MiB limit' USING ERRCODE = '22023';
  END IF;
  v_protocol := (p_request ->> 'protocol_version')::INTEGER;
  IF v_protocol IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'unsupported protocol_version; expected 1' USING ERRCODE = '22023';
  END IF;

  v_device := p_request -> 'device';
  IF v_device IS NULL OR pg_catalog.jsonb_typeof(v_device) <> 'object' THEN
    RAISE EXCEPTION 'device must be a JSON object' USING ERRCODE = '22023';
  END IF;
  v_device_id := (v_device ->> 'device_id')::UUID;
  v_platform := v_device ->> 'platform';
  v_app_version := v_device ->> 'app_version';
  IF v_device_id IS NULL
     OR v_device_id = '00000000-0000-0000-0000-000000000000'::UUID
     OR (v_device ->> 'device_id') IS DISTINCT FROM v_device_id::TEXT
     OR v_platform IS NULL
     OR v_platform NOT IN ('android', 'ios', 'desktop')
     OR v_app_version IS NULL
     OR pg_catalog.char_length(pg_catalog.btrim(v_app_version)) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'invalid device descriptor' USING ERRCODE = '22023';
  END IF;

  -- Same lock order as register, push and ack.
  SELECT s.current_change_seq
    INTO v_current_change_seq
    FROM memento_data.memento_sync_user_state AS s
   WHERE s.owner_id = v_owner_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'sync user state is missing; register the device first'
      USING ERRCODE = '55000';
  END IF;

  SELECT d.platform, d.revoked_at
    INTO v_stored_platform, v_revoked_at
   FROM memento_data.memento_sync_devices AS d
   WHERE d.owner_id = v_owner_id AND d.device_id = v_device_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'device is not registered' USING ERRCODE = '42501';
  END IF;
  IF v_stored_platform IS DISTINCT FROM v_platform THEN
    RAISE EXCEPTION 'device platform does not match registration'
      USING ERRCODE = '22023';
  END IF;
  IF v_revoked_at IS NOT NULL THEN
    RAISE EXCEPTION 'device is revoked' USING ERRCODE = '42501';
  END IF;

  IF pg_catalog.jsonb_typeof(p_request -> 'after_cursor') <> 'object' THEN
    RAISE EXCEPTION 'after_cursor must be a JSON object' USING ERRCODE = '22023';
  END IF;
  v_after := (p_request -> 'after_cursor' ->> 'sequence')::BIGINT;
  v_limit := (p_request ->> 'limit')::INTEGER;
  IF v_after IS NULL OR v_after < 0 THEN
    RAISE EXCEPTION 'after_cursor.sequence must be non-negative'
      USING ERRCODE = '22023';
  END IF;
  IF v_limit IS NULL OR v_limit NOT BETWEEN 1 AND 15 THEN
    RAISE EXCEPTION 'limit must be between 1 and 15' USING ERRCODE = '22023';
  END IF;

  IF v_after > v_current_change_seq THEN
    RAISE EXCEPTION 'after_cursor is ahead of the server cursor'
      USING ERRCODE = '22023';
  END IF;

  SELECT
    COALESCE(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'entity_type', page.entity_type,
          'entity_id', page.entity_id,
          'server_version', page.server_version,
          'change_seq', page.change_seq,
          'schema_version', page.schema_version,
          'client_updated_at', page.client_updated_at,
          'is_deleted', page.is_deleted,
          'payload', page.payload
        ) ORDER BY page.change_seq
      ),
      '[]'::JSONB
    ),
    COALESCE(pg_catalog.max(page.change_seq), v_after)
  INTO v_records, v_next
  FROM (
    SELECT c.entity_type, c.entity_id, c.server_version, c.change_seq,
           c.schema_version, c.client_updated_at, c.is_deleted, c.payload
      FROM memento_data.memento_sync_changes AS c
     WHERE c.owner_id = v_owner_id AND c.change_seq > v_after
     ORDER BY c.change_seq
     LIMIT v_limit
  ) AS page;

  IF v_next > v_after THEN
    SELECT EXISTS (
      SELECT 1
        FROM memento_data.memento_sync_changes AS c
       WHERE c.owner_id = v_owner_id AND c.change_seq > v_next
    ) INTO v_has_more;
  END IF;

  UPDATE memento_data.memento_sync_devices AS d SET
    app_version = v_app_version,
    updated_at = pg_catalog.clock_timestamp(),
    last_seen_at = pg_catalog.clock_timestamp()
  WHERE d.owner_id = v_owner_id AND d.device_id = v_device_id;

  RETURN pg_catalog.jsonb_build_object(
    'protocol_version', 1,
    'from_cursor', pg_catalog.jsonb_build_object('sequence', v_after),
    'next_cursor', pg_catalog.jsonb_build_object('sequence', v_next),
    'records', v_records,
    'has_more', v_has_more
  );
END;
$$;

-- --------------------------------------------------------------------------
-- RPC: monotonically acknowledge a cursor for one registered device
-- --------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.memento_sync_ack_v1(p_request JSONB)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_owner_id UUID := auth.uid();
  v_protocol INTEGER;
  v_device JSONB;
  v_device_id UUID;
  v_platform TEXT;
  v_app_version TEXT;
  v_stored_platform TEXT;
  v_stored_app_version TEXT;
  v_last_acked_seq BIGINT;
  v_revoked_at TIMESTAMPTZ;
  v_cursor BIGINT;
  v_current_change_seq BIGINT;
BEGIN
  IF v_owner_id IS NULL THEN
    RAISE EXCEPTION 'authentication required' USING ERRCODE = '42501';
  END IF;
  IF p_request IS NULL OR pg_catalog.jsonb_typeof(p_request) <> 'object' THEN
    RAISE EXCEPTION 'p_request must be a JSON object' USING ERRCODE = '22023';
  END IF;
  IF pg_catalog.pg_column_size(p_request) > 4194304 THEN
    RAISE EXCEPTION 'p_request exceeds the 4 MiB limit' USING ERRCODE = '22023';
  END IF;
  v_protocol := (p_request ->> 'protocol_version')::INTEGER;
  IF v_protocol IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'unsupported protocol_version; expected 1' USING ERRCODE = '22023';
  END IF;

  v_device := p_request -> 'device';
  IF v_device IS NULL OR pg_catalog.jsonb_typeof(v_device) <> 'object' THEN
    RAISE EXCEPTION 'device must be a JSON object' USING ERRCODE = '22023';
  END IF;
  v_device_id := (v_device ->> 'device_id')::UUID;
  v_platform := v_device ->> 'platform';
  v_app_version := v_device ->> 'app_version';
  IF v_device_id IS NULL
     OR v_device_id = '00000000-0000-0000-0000-000000000000'::UUID
     OR (v_device ->> 'device_id') IS DISTINCT FROM v_device_id::TEXT
     OR v_platform IS NULL
     OR v_platform NOT IN ('android', 'ios', 'desktop')
     OR v_app_version IS NULL
     OR pg_catalog.char_length(pg_catalog.btrim(v_app_version)) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'invalid device descriptor' USING ERRCODE = '22023';
  END IF;
  IF pg_catalog.jsonb_typeof(p_request -> 'cursor') <> 'object' THEN
    RAISE EXCEPTION 'cursor must be a JSON object' USING ERRCODE = '22023';
  END IF;
  v_cursor := (p_request -> 'cursor' ->> 'sequence')::BIGINT;
  IF v_cursor IS NULL OR v_cursor < 0 THEN
    RAISE EXCEPTION 'cursor.sequence must be non-negative' USING ERRCODE = '22023';
  END IF;

  -- Same lock order as register, push and pull.
  SELECT s.current_change_seq
    INTO v_current_change_seq
    FROM memento_data.memento_sync_user_state AS s
   WHERE s.owner_id = v_owner_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'sync user state is missing; register the device first'
      USING ERRCODE = '55000';
  END IF;

  SELECT d.platform, d.app_version, d.last_acked_seq, d.revoked_at
    INTO v_stored_platform, v_stored_app_version, v_last_acked_seq, v_revoked_at
    FROM memento_data.memento_sync_devices AS d
   WHERE d.owner_id = v_owner_id AND d.device_id = v_device_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'device is not registered' USING ERRCODE = '42501';
  END IF;
  IF v_stored_platform IS DISTINCT FROM v_platform THEN
    RAISE EXCEPTION 'device platform does not match registration'
      USING ERRCODE = '22023';
  END IF;

  IF v_cursor > v_current_change_seq THEN
    RAISE EXCEPTION 'cursor is ahead of the server cursor' USING ERRCODE = '22023';
  END IF;

  IF v_revoked_at IS NULL THEN
    UPDATE memento_data.memento_sync_devices AS d SET
      app_version = v_app_version,
      last_acked_seq = CASE
        WHEN v_cursor > d.last_acked_seq THEN v_cursor
        ELSE d.last_acked_seq
      END,
      updated_at = pg_catalog.clock_timestamp(),
      last_seen_at = pg_catalog.clock_timestamp()
    WHERE d.owner_id = v_owner_id AND d.device_id = v_device_id
    RETURNING d.app_version, d.last_acked_seq
         INTO v_stored_app_version, v_last_acked_seq;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'protocol_version', 1,
    'device', pg_catalog.jsonb_build_object(
      'device_id', v_device_id,
      'platform', v_stored_platform,
      'app_version', v_stored_app_version
    ),
    'acknowledged_cursor', pg_catalog.jsonb_build_object(
      'sequence', v_last_acked_seq
    ),
    'device_status', CASE WHEN v_revoked_at IS NULL THEN 'active' ELSE 'revoked' END
  );
END;
$$;

-- --------------------------------------------------------------------------
-- Exact privileges. The private tables are not directly exposed by PostgREST;
-- these grants let SECURITY INVOKER RPCs operate while RLS remains authoritative.
-- --------------------------------------------------------------------------

REVOKE ALL ON ALL TABLES IN SCHEMA memento_data FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA memento_data FROM anon;
REVOKE ALL ON ALL TABLES IN SCHEMA memento_data FROM authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA memento_data FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA memento_data FROM anon;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA memento_data FROM authenticated;

GRANT USAGE ON SCHEMA memento_data TO authenticated;
GRANT SELECT, INSERT
  ON memento_data.memento_sync_user_state,
     memento_data.memento_sync_devices,
     memento_data.memento_sync_records
  TO authenticated;
GRANT UPDATE (current_change_seq, updated_at)
  ON memento_data.memento_sync_user_state TO authenticated;
GRANT UPDATE (app_version, last_acked_seq, updated_at, last_seen_at)
  ON memento_data.memento_sync_devices TO authenticated;
GRANT UPDATE (
    server_version, change_seq, schema_version, client_updated_at,
    is_deleted, payload, source_device_id
  )
  ON memento_data.memento_sync_records TO authenticated;
GRANT SELECT, INSERT
  ON memento_data.memento_sync_mutations,
     memento_data.memento_sync_changes
  TO authenticated;

REVOKE ALL ON FUNCTION memento_data.memento_sync_validate_record_revision()
  FROM PUBLIC;
REVOKE ALL ON FUNCTION memento_data.memento_sync_validate_record_revision()
  FROM anon;
REVOKE ALL ON FUNCTION memento_data.memento_sync_validate_record_revision()
  FROM authenticated;
REVOKE ALL ON FUNCTION memento_data.memento_sync_reject_change_rewrite()
  FROM PUBLIC;
REVOKE ALL ON FUNCTION memento_data.memento_sync_reject_change_rewrite()
  FROM anon;
REVOKE ALL ON FUNCTION memento_data.memento_sync_reject_change_rewrite()
  FROM authenticated;
REVOKE ALL ON FUNCTION memento_data.memento_sync_validate_payload_v1(
  TEXT, TEXT, INTEGER, BIGINT, BOOLEAN, JSONB
) FROM PUBLIC;
REVOKE ALL ON FUNCTION memento_data.memento_sync_validate_payload_v1(
  TEXT, TEXT, INTEGER, BIGINT, BOOLEAN, JSONB
) FROM anon;
REVOKE ALL ON FUNCTION memento_data.memento_sync_validate_payload_v1(
  TEXT, TEXT, INTEGER, BIGINT, BOOLEAN, JSONB
) FROM authenticated;
GRANT EXECUTE ON FUNCTION memento_data.memento_sync_validate_payload_v1(
  TEXT, TEXT, INTEGER, BIGINT, BOOLEAN, JSONB
) TO authenticated;

REVOKE ALL ON FUNCTION public.memento_register_device_v1(JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.memento_register_device_v1(JSONB) FROM anon;
REVOKE ALL ON FUNCTION public.memento_sync_push_v1(JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.memento_sync_push_v1(JSONB) FROM anon;
REVOKE ALL ON FUNCTION public.memento_sync_pull_v1(JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.memento_sync_pull_v1(JSONB) FROM anon;
REVOKE ALL ON FUNCTION public.memento_sync_ack_v1(JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.memento_sync_ack_v1(JSONB) FROM anon;

GRANT EXECUTE ON FUNCTION public.memento_register_device_v1(JSONB) TO authenticated;
GRANT EXECUTE ON FUNCTION public.memento_sync_push_v1(JSONB) TO authenticated;
GRANT EXECUTE ON FUNCTION public.memento_sync_pull_v1(JSONB) TO authenticated;
GRANT EXECUTE ON FUNCTION public.memento_sync_ack_v1(JSONB) TO authenticated;

COMMENT ON FUNCTION public.memento_register_device_v1(JSONB) IS
  'Memento v1 RPC: register or refresh the authenticated user device.';
COMMENT ON FUNCTION public.memento_sync_push_v1(JSONB) IS
  'Memento v1 RPC: idempotent optimistic-concurrency push for auth.uid().';
COMMENT ON FUNCTION public.memento_sync_pull_v1(JSONB) IS
  'Memento v1 RPC: pull append-only changes strictly after a per-user cursor.';
COMMENT ON FUNCTION public.memento_sync_ack_v1(JSONB) IS
  'Memento v1 RPC: monotonically acknowledge a processed cursor for one device.';

COMMIT;
