-- Unconfirmed batch before standalone photo reviews were separated from Live Photo pairs.
INSERT INTO pending(slot, operation) VALUES (1, CAST(
  '{"removals":{"_0":[
    {"identity":"live","target":"kept","members":["movie"],"audio":true,"status":"verify",
     "revisions":{},"covered":{},"candidateIDs":["movie"]},
    {"identity":"photo:new","target":"new","members":["old"],"audio":false,"status":"verify",
     "revisions":{},"covered":{},"candidateIDs":["old"],"upgrade":{
       "winner":{"byteCount":1234,"digest":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="},
       "old":{"old":{"byteCount":1024,"digest":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="}},
       "verifiedRevision":"r1"}}
  ]}}' AS BLOB));
