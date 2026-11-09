ROLLBACK;
BEGIN;

ALTER TABLE connector.fc_asset
    ALTER COLUMN description TYPE TEXT;

COMMIT;
