ROLLBACK;
BEGIN;

ALTER TABLE connector.ecosystem
DROP CONSTRAINT IF EXISTS ecosystem_credential_state_check;

ALTER TABLE connector.ecosystem
    ADD CONSTRAINT ecosystem_credential_state_check
        CHECK (
            credential_state IS NULL
                OR credential_state IN (
                                        'NOT_STARTED',
                                        'ACQUIRING',
                                        'ACQUIRED',
                                        'DISUSED'
                )
            );

COMMIT;