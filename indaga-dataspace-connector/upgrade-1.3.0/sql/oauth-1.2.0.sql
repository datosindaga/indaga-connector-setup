-- #OAUTH-71: Bugfix de borrado de usuarios (17/12/2025):
-- Eliminar las estadísticas al eliminar el workspace asociado
ALTER TABLE oauth.statistic_key DROP CONSTRAINT fk390vwohuayoo1j69gfo5t62kj;
ALTER TABLE oauth.statistic_key ADD CONSTRAINT fk390vwohuayoo1j69gfo5t62kj FOREIGN KEY (workspaceid) REFERENCES oauth.workspace(id) ON DELETE CASCADE;

-- Eliminar las estadísticas al eliminar la flyapp asociada
ALTER TABLE oauth.statistic_key DROP CONSTRAINT fkc3hsllkqht5maxiqx9cquoxjl;
ALTER TABLE oauth.statistic_key ADD CONSTRAINT fkc3hsllkqht5maxiqx9cquoxjl FOREIGN KEY (flyappid) REFERENCES oauth.flyapp(id) ON DELETE CASCADE;

-- Eliminar en cascada las estadísticas
ALTER TABLE oauth.statistic_value DROP CONSTRAINT fkj49qeuunpox4233qcmpkd35cf;
ALTER TABLE oauth.statistic_value ADD CONSTRAINT fkj49qeuunpox4233qcmpkd35cf FOREIGN KEY (keyid) REFERENCES oauth.statistic_key(id) ON DELETE CASCADE;

-- Poner a NULL el usuario de un token audit cuando este sea eliminado
ALTER TABLE oauth.token_audit ALTER COLUMN user_id DROP NOT NULL;
ALTER TABLE oauth.token_audit DROP CONSTRAINT fksv25igq5bh1ot1r5j3pmnytja;
ALTER TABLE oauth.token_audit ADD CONSTRAINT fksv25igq5bh1ot1r5j3pmnytja FOREIGN KEY (user_id) REFERENCES oauth."user"(id) ON DELETE SET NULL;


-- Eliminar access_tokens cuyo workspace haya sido eliminado
ALTER TABLE oauth.access_token DROP CONSTRAINT fk3vm72molsdultva8e02w7qv9k;
ALTER TABLE oauth.access_token ADD CONSTRAINT fk3vm72molsdultva8e02w7qv9k FOREIGN KEY ("owner") REFERENCES oauth.workspace(id) ON DELETE CASCADE;

-- Eliminar los access_toknes por completo
ALTER TABLE oauth.access_token_scope DROP CONSTRAINT fk9hrsntm3cmrhb0ar1j7uvh3gc;
ALTER TABLE oauth.access_token_scope ADD CONSTRAINT fk9hrsntm3cmrhb0ar1j7uvh3gc FOREIGN KEY (id) REFERENCES oauth.access_token(id) ON DELETE CASCADE;

-----------------------------------------------------------------------------------------------------