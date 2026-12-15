-- a raw index the schema does not declare
CREATE INDEX "F_s_idx" ON "F"("s");
CREATE INDEX "F_t_idx" ON "F"("t");
DROP INDEX "F_t_idx";
