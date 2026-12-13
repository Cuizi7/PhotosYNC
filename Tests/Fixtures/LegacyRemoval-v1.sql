-- 0.4.0 could exit with one unconfirmed single-group removal.
INSERT INTO pending(slot, operation) VALUES (1, CAST(
  '{"removal":{"_0":{"identity":"legacy","target":"kept","members":["old"],"audio":true,"status":"verify","revisions":{},"covered":{}}}}'
  AS BLOB));
