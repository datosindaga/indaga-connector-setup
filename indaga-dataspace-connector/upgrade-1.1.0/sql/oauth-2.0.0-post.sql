-- Section 5 of 2.0.0.sql, applied AFTER auth 2.0 has started (Hibernate creates user_role/workspace_role).
-- -----------------------------------------------------------------------------
-- Section 5 — Back-fill FKs on user_role.user_id and workspace_role.workspace_id.
-- -----------------------------------------------------------------------------
-- Both are new tables in v2.0.0, so a fresh install picks the FK straight
-- from the entities' `columnDefinition` (see UserRole/WorkspaceRole). The
-- ALTERs below are defensive: any environment that first booted an early
-- version of this branch — where `user_id`/`workspace_id` were plain
-- BIGINT with no FK — kept those columns unchanged when the entities were
-- fixed, because `hbm2ddl.auto=update` does not backfill constraints on
-- existing columns. Guarded via `pg_constraint` so re-runs are no-ops and
-- so a properly fresh install doesn't try to add a constraint that's
-- already there under the same name.
--
-- ON DELETE CASCADE mirrors the entity: when a user or workspace goes,
-- its role assignments go too — the assignment row has no meaningful life
-- of its own without the target.

-- (a) user_role.user_id → oauth."user"(id). `user` is a Postgres reserved
--     word; the entity quotes it, the SQL has to as well.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
         WHERE conname = 'user_role_user_id_fkey'
           AND conrelid = 'oauth.user_role'::regclass
    ) THEN
        ALTER TABLE oauth.user_role
         ADD CONSTRAINT user_role_user_id_fkey
           FOREIGN KEY (user_id) REFERENCES oauth."user"(id) ON DELETE CASCADE;
    END IF;
END $$;

-- (b) workspace_role.workspace_id → oauth.workspace(id).
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
         WHERE conname = 'workspace_role_workspace_id_fkey'
           AND conrelid = 'oauth.workspace_role'::regclass
    ) THEN
        ALTER TABLE oauth.workspace_role
         ADD CONSTRAINT workspace_role_workspace_id_fkey
           FOREIGN KEY (workspace_id) REFERENCES oauth.workspace(id) ON DELETE CASCADE;
    END IF;
END $$;

-- =============================================================================
-- End of 2.0.0.sql
-- =============================================================================
