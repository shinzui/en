-- Keep the original text in the heap. PostgreSQL's hash access method stores
-- a fixed-size key and rechecks equality against the row, including for an
-- exclusion constraint. An array preserves field boundaries and normalizes the
-- nullable subject relation exactly as the original live unique index did.
ALTER TABLE relation_tuple ADD CONSTRAINT relation_tuple_live_exact
  EXCLUDE USING hash
    ((ARRAY[object_type, object_id, relation, subject_type, subject_id,
            coalesce(subject_relation, '')]) WITH =)
  WHERE (deleted_xid IS NULL);

DROP INDEX relation_tuple_live_unique;
DROP INDEX relation_tuple_object_hist_idx;
DROP INDEX relation_tuple_subject_hist_idx;

-- Fixed-width ID keys keep the remaining columns (especially the paging
-- cursor) in B-tree order. Readers use hashtext to seek and compare the whole
-- ID to resolve collisions. Both indexes cover soft-deleted history.
CREATE INDEX relation_tuple_object_hist_idx
  ON relation_tuple (object_type, hashtext(object_id), relation, id);
CREATE INDEX relation_tuple_subject_hist_idx
  ON relation_tuple
    (subject_type, hashtext(subject_id), coalesce(subject_relation, ''), object_type, relation, id);
