CREATE TABLE sources (
  id TEXT PRIMARY KEY, path TEXT UNIQUE NOT NULL, enabled INTEGER NOT NULL, removed INTEGER NOT NULL
);
CREATE TABLE links (
  path TEXT NOT NULL, stamp TEXT NOT NULL, target TEXT NOT NULL, matchedID TEXT NOT NULL,
  role TEXT NOT NULL, basis TEXT NOT NULL, identity TEXT, bytes INTEGER, digest BLOB,
  PRIMARY KEY(path, stamp),
  CHECK ((bytes IS NULL AND digest IS NULL) OR
         (bytes IS NOT NULL AND bytes > 0 AND digest IS NOT NULL AND length(digest) = 32))
);
CREATE INDEX links_target ON links(target);
CREATE TABLE linkedAssets (target TEXT PRIMARY KEY, snapshot BLOB NOT NULL);
CREATE TABLE portraits (target TEXT PRIMARY KEY, evidence BLOB NOT NULL);
CREATE TABLE analysis (
  key TEXT NOT NULL, representation TEXT NOT NULL, kind TEXT NOT NULL,
  revision TEXT, rule TEXT NOT NULL, payload BLOB, width INTEGER, height INTEGER, digest BLOB,
  PRIMARY KEY(key, representation, kind)
);
CREATE TABLE pairs (identity TEXT PRIMARY KEY, record BLOB NOT NULL);
CREATE TABLE pending (slot INTEGER PRIMARY KEY CHECK(slot = 1), operation BLOB NOT NULL, placeholder TEXT);
CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
PRAGMA application_id = 0x5053594E;
PRAGMA user_version = 2;
