-- =============================================================================
-- FlyThings OAuth — v2.0.0 schema-adjacent migrations
-- =============================================================================
--
-- Schema for new entities is created by Hibernate on startup
-- (hibernate.hbm2ddl.auto=update). Base data (5 system roles + their default
-- scope sets) is seeded from the Auth flyapp's own `onStart` registration,
-- as FLYAPP-owned custom_role rows. Neither belongs in this file.
--
-- What lives here: one-shot data rewrites over pre-existing rows that Hibernate
-- can't infer from the JPA entities. Idempotent (guarded with WHERE clauses
-- that no-op on a second run).
--
-- Sections:
--   1. Rename flyapp_scope prefix separator '_' → ':' (OAuth 2.0 idiomatic).
--   2. Purge the legacy `oauth:AUTO_CREATION_DELEGATE` scope row now that Auth
--      registers `auth:workspace:team:auto-create` on boot.
--   3. Drop the SERIAL default off `oauth.access_token_scope.id` — pre-v2.0.0
--      the FK inherited SERIAL from AccessToken.id, giving the FK column a
--      spurious `DEFAULT nextval(...)`. Backend is now explicit INTEGER; the
--      SQL aligns the shipped table.
--   4. Add UNIQUE(scope) on `oauth.flyapp_scope` — required by the FK on the
--      new `oauth.role_scope.scope` column. Fresh installs get it inline from
--      FlyAppScope.scope's `columnDefinition`; flyapp_scope pre-dates this
--      feature, and hbm2ddl.auto=update never alters an existing column, so
--      on shipped DBs the constraint has to be added explicitly.
--   5. Back-fill FK constraints on `oauth.user_role.user_id` and
--      `oauth.workspace_role.workspace_id`. Both tables are new in v2.0.0,
--      so fresh installs get the FK from the entities' `columnDefinition`;
--      any DB that created these tables during an earlier pre-fix branch
--      install still needs the ALTER because hbm2ddl.auto=update never
--      backfills constraints. Idempotent.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- Section 1 — Migrate `oauth.flyapp_scope.scope` prefix separator '_' → ':'.
-- -----------------------------------------------------------------------------
-- Historical format:  <flyappName>_<SCOPE_NAME>
-- New format:         <flyappName>:<SCOPE_NAME>   (OAuth 2.0 idiomatic)
--
-- Only replace the FIRST underscore (the namespace/name boundary). Suffix
-- underscores in scope names (e.g. AUTO_CREATION_DELEGATE) stay intact.
-- Guard with `NOT LIKE '%:%'` for idempotency — a second run finds no rows
-- because the previous UPDATE already added ':' to every migrated scope.
UPDATE oauth.flyapp_scope
   SET scope = regexp_replace(scope, '^([^_]+)_', '\1:')
 WHERE scope NOT LIKE '%:%'
   AND scope LIKE '%\_%' ESCAPE '\';


-- -----------------------------------------------------------------------------
-- Section 2 — Purge the legacy AUTO_CREATION_DELEGATE flyapp_scope row.
-- -----------------------------------------------------------------------------
-- Auth used to register `oauth:AUTO_CREATION_DELEGATE` (via
-- core.util.configuration.Scopes / ScopeRolesStr). From v2.0.0 it registers
-- `auth:workspace:team:auto-create` (AuthScopes.WORKSPACE_TEAM_AUTO_CREATE)
-- via its own onStart. The stale row would otherwise linger indefinitely
-- because FlyAppServiceImpl also auto-diffs and prunes scopes not in the
-- current declaration on register — but that path only fires when a flyapp
-- re-registers, and the stale row could exist across multiple deploys.
-- Explicit DELETE here for a clean one-shot.
DELETE FROM oauth.flyapp_scope
 WHERE scope = 'oauth:AUTO_CREATION_DELEGATE';

-- -----------------------------------------------------------------------------
-- Section 3 — Drop the SERIAL default off `access_token_scope.id`.
-- -----------------------------------------------------------------------------
-- The FK column was created by Hibernate.update prior to v2.0.0 inheriting
-- SERIAL from AccessToken.id (its target PK). SERIAL implies both NOT NULL
-- (correct here — a scope row always references an access_token) and a
-- DEFAULT nextval('access_token_scope_id_seq') that would fire on any insert
-- that omitted the FK, silently pointing the scope at a non-existent access
-- token. In practice every insert path provided the FK so the bug never
-- surfaced, but the fix from v2.0.0 (explicit @JoinColumn columnDefinition
-- = "INTEGER") drops the DEFAULT going forward. This ALTER makes shipped
-- databases match — safe no-op if the DEFAULT is already gone. The sequence
-- itself is left in place; nothing else references it and dropping it would
-- fail if any residual DEFAULT is still bound.
ALTER TABLE oauth.access_token_scope ALTER COLUMN id DROP DEFAULT;

-- -----------------------------------------------------------------------------
-- Section 4 — UNIQUE(scope) on flyapp_scope to back the FK from role_scope.
-- -----------------------------------------------------------------------------
-- The new `oauth.role_scope` table (introduced by custom-scoped-roles) has
-- its `scope` column declared as a FK to `oauth.flyapp_scope(scope)` via
-- `columnDefinition` on Role.directScopes. Postgres requires the referenced
-- column to be UNIQUE or PK, and `flyapp_scope` is a legacy table that
-- pre-dates this feature — the constraint isn't there on any shipped DB.
-- On a fresh install Hibernate gets the constraint from the inline
-- `CONSTRAINT flyapp_scope_scope_unique UNIQUE` in FlyAppScope.scope's
-- `columnDefinition`, which lands in the CREATE TABLE itself. That path does
-- nothing here: `hbm2ddl.auto=update` never alters an existing column, so on
-- any shipped DB the constraint has to come from the ALTER below. Without it,
-- the api's first startup after the deploy fails when Hibernate creates
-- `role_scope` and Postgres rejects its REFERENCES clause.
--
-- (a) De-dupe rows by `scope`. The UNIQUE below fails if any string is
--     present in more than one row. `a.ctid > b.ctid` keeps whichever row
--     comes first physically — arbitrary but deterministic; both rows
--     carry the same string so either satisfies future references. `ctid`
--     rather than a key column because this is an @ElementCollection table
--     with no surrogate id (1.0.3.sql renamed the old `id` to `flyapp_id`),
--     and it also collapses exact duplicates within the same `flyapp_id`.
--     Namespaced scopes (`<flyapp>:<name>`) rule out real collisions in
--     practice, so on healthy DBs this DELETE is a no-op.
DELETE FROM oauth.flyapp_scope a
 USING oauth.flyapp_scope b
 WHERE a.ctid > b.ctid AND a.scope = b.scope;

-- (b) Add the UNIQUE constraint. Guarded via pg_constraint lookup so
--     re-running the migration is a no-op — the name matches the one
--     FlyAppScope.scope's `columnDefinition` gives the inline constraint on
--     fresh DBs, so both paths converge on the same constraint name and this
--     guard correctly no-ops whichever way the DB got there.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
         WHERE conname = 'flyapp_scope_scope_unique'
           AND conrelid = 'oauth.flyapp_scope'::regclass
    ) THEN
        ALTER TABLE oauth.flyapp_scope
         ADD CONSTRAINT flyapp_scope_scope_unique UNIQUE (scope);
    END IF;
END $$;

