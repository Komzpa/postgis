-- Default import folds ASCII only. Literal import exposes the DBF names.
-- The longer field is clipped at a complete character before export.
SELECT "1234567_01", "12345678", "1234567_02", ST_AsText(geom) FROM folded_import;
SELECT "1234567_01", "12345678", "1234567_02", ST_AsText(geom) FROM literal_import;
DROP TABLE folded_import, literal_import;
