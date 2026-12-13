-- Frozen schema used by the synthetic 0.4.0 inputs.
CREATE TABLE sources (
  id TEXT PRIMARY KEY, path TEXT UNIQUE NOT NULL, enabled INTEGER NOT NULL, removed INTEGER NOT NULL
);
CREATE TABLE files (
  sourceID TEXT NOT NULL, relativePath TEXT NOT NULL, stamp TEXT NOT NULL, skipReason TEXT,
  successID TEXT, successStamp TEXT, PRIMARY KEY(sourceID, relativePath)
);
CREATE TABLE analysis (
  key TEXT NOT NULL, representation TEXT NOT NULL, kind TEXT NOT NULL,
  revision TEXT, rule TEXT NOT NULL, payload BLOB, width INTEGER, height INTEGER, digest BLOB,
  PRIMARY KEY(key, representation, kind)
);
CREATE TABLE pairs (identity TEXT PRIMARY KEY, record BLOB NOT NULL);
CREATE TABLE pending (slot INTEGER PRIMARY KEY CHECK(slot = 1), operation BLOB NOT NULL, placeholder TEXT);
CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
PRAGMA user_version = 1;
