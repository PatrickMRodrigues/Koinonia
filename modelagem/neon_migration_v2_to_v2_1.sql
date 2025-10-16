-- ================================================================
-- Neon migration: v2 -> v2.1 (safe/idem-potent where possible)
-- Generated: 2025-10-16T10:33:56.675722Z
-- Notes:
-- - Uses IF EXISTS / IF NOT EXISTS and DO blocks to keep it re-runnable.
-- - Tailored to the schema you shared (church mgmt).
-- ================================================================

BEGIN;

-- ------------------------------------------------
-- 1) MEMBERS: fix date consistency (precedence)
-- ------------------------------------------------
ALTER TABLE members DROP CONSTRAINT IF EXISTS chk_dates_consistency;

ALTER TABLE members ADD CONSTRAINT chk_dates_consistency
CHECK (
  (baptism_date   IS NULL OR (birth_date IS NULL OR baptism_date   >= birth_date)) AND
  (admission_date IS NULL OR (birth_date IS NULL OR admission_date >= birth_date)) AND
  (conversion_date IS NULL OR (birth_date IS NULL OR conversion_date >= birth_date))
);

-- If you prefer to REQUIRE birth_date when any of the three is present,
-- replace the constraint above with the stricter version from the README.

-- ------------------------------------------------
-- 2) MEMBERS: FTS index with COALESCE (NULL-safe)
-- ------------------------------------------------
DROP INDEX IF EXISTS ix_members_fulltext;
CREATE INDEX IF NOT EXISTS ix_members_fulltext
  ON members
  USING GIN (to_tsvector('portuguese',
    COALESCE(full_name,'') || ' ' || COALESCE(observations,'')
  ));

-- ------------------------------------------------
-- 3) CONTRIBUTIONS monthly view: correct GROUP BY
-- ------------------------------------------------
CREATE OR REPLACE VIEW monthly_contributions AS
SELECT 
  church_id,
  fund_id,
  DATE_TRUNC('month', contribution_date) AS month,
  SUM(amount) AS total
FROM contributions 
GROUP BY church_id, fund_id, DATE_TRUNC('month', contribution_date)
ORDER BY month DESC;

-- ------------------------------------------------
-- 4) PLEDGES: date interval check
-- ------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_pledges_dates'
      AND conrelid = 'pledges'::regclass
  ) THEN
    ALTER TABLE pledges
      ADD CONSTRAINT chk_pledges_dates
      CHECK (end_date IS NULL OR end_date >= start_date);
  END IF;
END$$;

-- ------------------------------------------------
-- 5) EVENT_ATTENDANCE: prevent duplicate check-ins
--    (allow unique per member OR per visitor_name within an event)
-- ------------------------------------------------
CREATE UNIQUE INDEX IF NOT EXISTS ux_event_att_member
  ON event_attendance(event_id, member_id)
  WHERE member_id IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS ux_event_att_visitor
  ON event_attendance(event_id, visitor_name)
  WHERE member_id IS NULL AND visitor_name IS NOT NULL;

-- (Optionally keep the original UNIQUE(event_id, member_id, visitor_name)
--  it won't conflict with the partial uniques, but the partial ones close gaps.)

-- ------------------------------------------------
-- 6) EMAIL uniqueness per church (optional multi-tenant mode)
--    We drop existing UNIQUE(email) constraints on members/users
--    and replace by unique indexes (church_id, email).
-- ------------------------------------------------

-- MEMBERS: drop any UNIQUE constraint on column "email"
DO $$
DECLARE
  c RECORD;
BEGIN
  FOR c IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'members'::regclass
      AND contype = 'u'
      AND conkey = ARRAY[
        -- Find attnum for 'email'
        (SELECT attnum FROM pg_attribute
         WHERE attrelid = 'members'::regclass AND attname = 'email')
      ]
  LOOP
    EXECUTE format('ALTER TABLE members DROP CONSTRAINT %I', c.conname);
  END LOOP;
END$$;

-- USERS: drop any UNIQUE constraint on column "email"
DO $$
DECLARE
  c RECORD;
BEGIN
  FOR c IN
    SELECT conname
    FROM pg_constraint
    WHERE conrelid = 'users'::regclass
      AND contype = 'u'
      AND conkey = ARRAY[
        (SELECT attnum FROM pg_attribute
         WHERE attrelid = 'users'::regclass AND attname = 'email')
      ]
  LOOP
    EXECUTE format('ALTER TABLE users DROP CONSTRAINT %I', c.conname);
  END LOOP;
END$$;

-- Create scoped unique indexes (ignore soft-deleted members)
CREATE UNIQUE INDEX IF NOT EXISTS ux_members_church_email_active
  ON members(church_id, email)
  WHERE deleted_at IS NULL AND email IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS ux_users_church_email
  ON users(church_id, email);

-- ------------------------------------------------
-- 7) MEMBERS: media_files must be array when present
-- ------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_media_files_array'
      AND conrelid = 'members'::regclass
  ) THEN
    ALTER TABLE members
      ADD CONSTRAINT chk_media_files_array
      CHECK (media_files IS NULL OR jsonb_typeof(media_files) = 'array');
  END IF;
END$$;

-- ------------------------------------------------
-- 8) Helpful FK indexes (performance)
-- ------------------------------------------------

-- members
CREATE INDEX IF NOT EXISTS ix_members_church   ON members(church_id);
CREATE INDEX IF NOT EXISTS ix_members_campus   ON members(campus_id);
CREATE INDEX IF NOT EXISTS ix_members_family   ON members(family_id);

-- groups
CREATE INDEX IF NOT EXISTS ix_groups_church    ON groups(church_id);
CREATE INDEX IF NOT EXISTS ix_groups_campus    ON groups(campus_id);
CREATE INDEX IF NOT EXISTS ix_groups_leader    ON groups(leader_id);

-- member_group
CREATE INDEX IF NOT EXISTS ix_member_group_group  ON member_group(group_id);

-- funds / contributions
CREATE INDEX IF NOT EXISTS ix_funds_church     ON funds(church_id);
CREATE INDEX IF NOT EXISTS ix_batches_church   ON contribution_batches(church_id);
CREATE INDEX IF NOT EXISTS ix_contrib_church   ON contributions(church_id);
CREATE INDEX IF NOT EXISTS ix_contrib_batch    ON contributions(batch_id);

-- events
CREATE INDEX IF NOT EXISTS ix_events_church    ON events(church_id);
CREATE INDEX IF NOT EXISTS ix_events_campus    ON events(campus_id);
CREATE INDEX IF NOT EXISTS ix_reg_event        ON event_registrations(event_id);
CREATE INDEX IF NOT EXISTS ix_att_event        ON event_attendance(event_id);

-- audit
CREATE INDEX IF NOT EXISTS ix_audit_entity     ON audit_log(entity, entity_id);

-- ------------------------------------------------
-- 9) BRIN indexes for time-range scans (optional but recommended)
-- ------------------------------------------------
CREATE INDEX IF NOT EXISTS brin_contributions_created_at ON contributions USING BRIN(created_at);
CREATE INDEX IF NOT EXISTS brin_audit_occurred_at        ON audit_log    USING BRIN(occurred_at);

COMMIT;

-- ================================================================
-- OPTIONAL SNIPPETS (commented out)
-- ================================================================
-- -- Enforce capacity on registrations (auto-WAITLIST when full)
-- CREATE OR REPLACE FUNCTION enforce_event_capacity()
-- RETURNS TRIGGER LANGUAGE plpgsql AS $$
-- DECLARE cap INT; cur_count INT;
-- BEGIN
--   SELECT capacity INTO cap FROM events WHERE id = NEW.event_id;
--   IF cap IS NOT NULL THEN
--     SELECT COUNT(*) INTO cur_count
--       FROM event_registrations
--       WHERE event_id = NEW.event_id AND status IN ('REGISTERED','CHECKED_IN','WAITLIST');
--     IF cur_count >= cap AND NEW.status = 'REGISTERED' THEN
--       NEW.status := 'WAITLIST';
--     END IF;
--   END IF;
--   RETURN NEW;
-- END $$;
--
-- DROP TRIGGER IF EXISTS trg_enforce_capacity ON event_registrations;
-- CREATE TRIGGER trg_enforce_capacity
--   BEFORE INSERT OR UPDATE ON event_registrations
--   FOR EACH ROW EXECUTE FUNCTION enforce_event_capacity();
