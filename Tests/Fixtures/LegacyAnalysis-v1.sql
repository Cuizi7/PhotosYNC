-- The source image's media type was unknown and its visual analysis returned nil.
INSERT INTO analysis VALUES
  ('@photo.path', 'original', 'info', '@photo.stamp', 'sscd320-v1',
   CAST('{"kind":"photo","hasAudio":false}' AS BLOB), NULL, NULL, NULL),
  ('@photo.path', 'original', 'vector', '@photo.stamp', 'sscd320-v1', NULL, NULL, NULL, NULL);

-- Interrupted after comparing the MOV, before recording a revision for the target.
INSERT INTO pairs VALUES ('11111111-2222-3333-4444-555555555555', CAST(json_object(
  'identity', '11111111-2222-3333-4444-555555555555', 'target', 'native',
  'members', json_array(), 'audio', json('true'), 'status', 'verify',
  'revisions', json_object(), 'covered', json_object('@movie.path', '@movie.stamp')
) AS BLOB));
