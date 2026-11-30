SELECT * FROM topology.layer;
\d upgrade_test.feature

DO $test$
BEGIN
  IF EXISTS (SELECT 1 FROM upgrade_test.domain_trigger_audit) THEN
    RAISE EXCEPTION 'domain storage rewrite fired an application UPDATE trigger';
  END IF;
	IF EXISTS (
		SELECT 1 FROM upgrade_test.feature
		WHERE (tg).topology_id IS DISTINCT FROM old_topology_id
		   OR (tg).layer_id IS DISTINCT FROM old_layer_id
		   OR (tg).id IS DISTINCT FROM old_id
		   OR (tg).type IS DISTINCT FROM old_type
		   OR (pg_catalog.pg_column_size(tg) IS NULL) IS DISTINCT FROM old_tg_is_null
	) THEN
		RAISE EXCEPTION 'TopoGeometry values were corrupted during integer-to-bigint upgrade';
	END IF;
END
$test$;

DO $test$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM upgrade_test.domain_generated_carrier
    WHERE source::text = '{{2,3}}' AND val::text = '{{2,3}}'
  ) THEN
    RAISE EXCEPTION 'topology upgrade did not refresh a stored generated domain column';
  END IF;
	IF (SELECT pg_catalog.count(*) FROM upgrade_test.topogeometry_upgrade_audit) <> 0 THEN
		RAISE EXCEPTION 'application audit trigger fired during TopoGeometry migration';
	END IF;
	IF EXISTS (
		SELECT 1 FROM upgrade_test.force_rls_carrier
		WHERE (tg).id IS DISTINCT FROM expected_id
	) THEN
		RAISE EXCEPTION 'FORCE ROW LEVEL SECURITY hid TopoGeometry carrier rows';
	END IF;
END
$test$;
DROP TRIGGER topogeometry_upgrade_lock_check ON upgrade_test.feature;
DROP FUNCTION upgrade_test.reject_topogeometry_upgrade_trigger();
DROP TRIGGER topogeometry_upgrade_audit ON upgrade_test.generated_carrier;
DROP FUNCTION upgrade_test.audit_topogeometry_upgrade();
DROP TABLE upgrade_test.topogeometry_upgrade_audit;

INSERT INTO upgrade_test.default_carrier(k) VALUES (1);
DO $test$
BEGIN
	IF NOT EXISTS (
		SELECT 1 FROM upgrade_test.default_carrier
		WHERE k = 1
		  AND (tg).topology_id = 1 AND (tg).layer_id = 1
		  AND (tg).id = 1 AND (tg).type = 1
	) THEN
		RAISE EXCEPTION 'TopoGeometry default changed during integer-to-bigint upgrade';
	END IF;
END
$test$;

SELECT original.expression AS default_before,
	pg_catalog.pg_get_expr(ad.adbin, ad.adrelid) AS default_after,
	original.expression IS NOT DISTINCT FROM
		pg_catalog.pg_get_expr(ad.adbin, ad.adrelid) AS expression_text_unchanged
FROM upgrade_test.volatile_default_expression_before AS original
JOIN pg_catalog.pg_attrdef AS ad
	ON ad.adrelid = 'upgrade_test.volatile_default_carrier'::regclass;

DO $test$
DECLARE
	default_before text;
	default_after text;
	value_before topology.topogeometry;
	value_after topology.topogeometry;
BEGIN
	SELECT original.expression, pg_catalog.pg_get_expr(ad.adbin, ad.adrelid)
	INTO default_before, default_after
	FROM upgrade_test.volatile_default_expression_before AS original
	JOIN pg_catalog.pg_attrdef AS ad
		ON ad.adrelid = 'upgrade_test.volatile_default_carrier'::regclass;
	PERFORM pg_catalog.setval('upgrade_test.volatile_default_sequence', 99, true);
	EXECUTE 'SELECT (' || default_before || ').*' INTO value_before;
	PERFORM pg_catalog.setval('upgrade_test.volatile_default_sequence', 99, true);
	EXECUTE 'SELECT (' || default_after || ').*' INTO value_after;
	IF value_before::text IS DISTINCT FROM value_after::text THEN
		RAISE EXCEPTION 'volatile TopoGeometry defaults evaluate differently: before %, after %',
			value_before, value_after;
	END IF;
	PERFORM pg_catalog.setval('upgrade_test.volatile_default_sequence', 100, true);
	RAISE NOTICE 'default expressions evaluate equally: %, text identical: %',
		value_before, default_before = default_after;
END
$test$;

INSERT INTO upgrade_test.volatile_default_carrier(k) VALUES (2);
DO $test$
BEGIN
	IF (SELECT (tg).id FROM upgrade_test.volatile_default_carrier WHERE k = 1) <> 100
		OR (SELECT (tg).id FROM upgrade_test.volatile_default_carrier WHERE k = 2) <> 101
		OR (SELECT last_value FROM upgrade_test.volatile_default_sequence) <> 101 THEN
		RAISE EXCEPTION 'volatile TopoGeometry default was evaluated or frozen during upgrade';
	END IF;
END
$test$;

DO $upgrade_generated$
BEGIN
	-- Pre-17 refusal and retry are tested in the self-contained before hook.
	-- This post-upgrade preservation check applies to PostgreSQL 17+, where
	-- the before hook creates the generated columns for the original scenario.
	IF pg_catalog.current_setting('server_version_num')::integer < 170000 THEN
		RETURN;
	END IF;
END
$upgrade_generated$;

DO $test$
BEGIN
	IF pg_catalog.current_setting('server_version_num')::integer < 170000 THEN
		RETURN;
	END IF;

	IF (SELECT count(*) FROM upgrade_test.generated_carrier) <> 2
		OR EXISTS (
			SELECT 1
			FROM upgrade_test.generated_carrier AS generated
		JOIN upgrade_test.feature AS feature ON feature.id = generated.k
			WHERE generated.tg_id IS DISTINCT FROM (feature.tg).id
		) THEN
		RAISE EXCEPTION 'TopoGeometry generated column values changed during upgrade';
	END IF;

	IF NOT EXISTS (
		SELECT 1
		FROM pg_catalog.pg_attribute AS a
		WHERE a.attrelid = 'upgrade_test.generated_carrier'::regclass
		  AND a.attname = 'tg_id'
		  AND a.attgenerated = 's'
	) THEN
		RAISE EXCEPTION 'TopoGeometry generated column lost its generation expression';
	END IF;

	IF NOT EXISTS (
		SELECT 1
		FROM pg_catalog.pg_index AS i
		WHERE i.indexrelid = 'upgrade_test.generated_carrier_tg_id_idx'::regclass
		  AND i.indisvalid
	) THEN
		RAISE EXCEPTION 'TopoGeometry generated-column index was not restored';
	END IF;
END
$test$;

DO $test$
BEGIN
	IF pg_catalog.current_setting('server_version_num')::integer < 170000 THEN
		RETURN;
	END IF;

	IF EXISTS (
		SELECT 1 FROM upgrade_test.nested_generated_carrier
		WHERE tg_id IS DISTINCT FROM ((payload).tg).id
	) THEN
		RAISE EXCEPTION 'Nested TopoGeometry generated column values changed during upgrade';
	END IF;
END
$test$;

DO $test$
BEGIN
	IF (SELECT count(*) FROM upgrade_test.expression_index) <> 1
		OR (SELECT (tg).id FROM upgrade_test.expression_index) IS NULL THEN
		RAISE EXCEPTION 'TopoGeometry expression-index carrier was changed during upgrade';
	END IF;

	IF NOT EXISTS (
		SELECT 1
		FROM pg_catalog.pg_index AS i
		JOIN pg_catalog.pg_class AS idx ON idx.oid = i.indexrelid
		WHERE idx.oid = 'upgrade_test.expression_index_tg_id_idx'::regclass
		  AND i.indisvalid
	) THEN
		RAISE EXCEPTION 'TopoGeometry expression index was not rebuilt after upgrade';
	END IF;

	PERFORM (tg).id FROM upgrade_test.expression_index;
END
$test$;

DO $$
DECLARE
	call_count integer;
BEGIN
	SELECT calls.call_count
	INTO call_count
	FROM public.upgrade_test_pg_get_function_result_calls AS calls;

	IF call_count <> 0 THEN
		RAISE EXCEPTION
			'public.pg_get_function_result(regprocedure) was called % time(s) during extension upgrade',
			call_count;
	END IF;
END;
$$ LANGUAGE plpgsql;

DROP FUNCTION public.pg_get_function_result(regprocedure);
DROP TABLE public.upgrade_test_pg_get_function_result_calls;

DO $test$
BEGIN
	IF EXISTS (
		SELECT 1 FROM public.upgrade_add_column_overload_marker
	) THEN
		RAISE EXCEPTION
			'postgis_topology update called the public text overload';
	END IF;

	IF NOT EXISTS (
		SELECT 1
		FROM information_schema.columns
		WHERE table_schema = 'topology'
		  AND table_name = 'topology'
		  AND column_name = 'useslargeids'
		  AND data_type = 'boolean'
		  AND is_nullable = 'NO'
		  AND column_default = 'false'
	) THEN
		RAISE EXCEPTION
			'postgis_topology update did not add useslargeids safely';
	END IF;
END
$test$;

DROP FUNCTION public._postgis_add_column_to_table(
	text, text, text, boolean, text, text
);
DROP TABLE public.upgrade_add_column_overload_marker;

DO $postgis_upgrade_test$
BEGIN
	IF EXISTS (
		SELECT 1
		FROM upgrade_test.domain_constraint_callback
	) THEN
		RAISE EXCEPTION 'Topology upgrade invoked a non-catalog domain constraint callback';
	END IF;
END
$postgis_upgrade_test$;

DROP FUNCTION public.array_upper(bigint[], integer);
DROP FUNCTION public.array_lower(bigint[], integer);

-- https://trac.osgeo.org/postgis/ticket/5983
SELECT topology.FixCorruptTopoGeometryColumn(schema_name, table_name, feature_column)
    FROM topology.layer;

\d upgrade_test.feature

-- See https://trac.osgeo.org/postgis/ticket/5102
SELECT topology.CopyTopology('upgrade_test', 'upgrade_test_copy');
DO $test$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM upgrade_test.domain_test
    WHERE a = '{1,2}'::topology.topoelement
      AND b = '{{2,3}}'::topology.topoelementarray
  ) THEN
    RAISE EXCEPTION 'topoelement domain storage was not rewritten';
  END IF;
END
$test$;

INSERT INTO upgrade_test.domain_test values (
  '{1,2}'::topology.topoelement,
  '{{2,3}}'::topology.topoelementarray
);

DO $test$
BEGIN
	IF NOT EXISTS (
		SELECT 1 FROM ONLY upgrade_test.inherited_parent
		WHERE id=101 AND label='kept' AND (tg).id=1 AND (tg).type=2
	) OR NOT EXISTS (
		SELECT 1 FROM ONLY upgrade_test.inherited_child_a
		WHERE id=102 AND label='kept' AND extra='child a'
		  AND (tg).id=1 AND (tg).type=2
	) OR NOT EXISTS (
		SELECT 1 FROM ONLY upgrade_test.inherited_child_b
		WHERE id=103 AND label='kept' AND extra=103
		  AND (tg).id=1 AND (tg).type=2
	) OR EXISTS (
		SELECT 1 FROM pg_catalog.pg_class AS c
		JOIN pg_catalog.pg_attribute AS a ON a.attrelid=c.oid
		WHERE c.oid IN (
			'upgrade_test.inherited_parent'::regclass,
			'upgrade_test.inherited_child_a'::regclass,
			'upgrade_test.inherited_child_b'::regclass)
		  AND a.attname='tg' AND a.attnum<>3
	) THEN
		RAISE EXCEPTION 'inherited carrier values or column position changed';
	END IF;
END
$test$;

SELECT * FROM topology.layer;

INSERT INTO upgrade_test.domain_test values (
  '{1,2}'::topology.topoelement,
  '{{2,3}}'::topology.topoelementarray
);

DO $$
BEGIN
    UPDATE upgrade_test.edge SET next_left_edge = -2, next_right_edge = 2
    WHERE edge_id = 1;

    IF NOT EXISTS (
        SELECT 1 FROM upgrade_test.edge_data
        WHERE edge_id = 1 AND abs_next_left_edge = 2 AND abs_next_right_edge = 2
    ) THEN
        RAISE EXCEPTION 'Topology extension upgrade did not install edge link synchronization';
    END IF;
END;
$$;

SELECT topology.DropTopology('upgrade_test');
SELECT topology.DropTopology('upgrade_test_copy');

-- The stale catalog row should survive the skipped trigger installation.
DO $test$
BEGIN
	IF NOT EXISTS (
		SELECT 1 FROM topology.topology WHERE name = 'dropped_schema_test'
	) THEN
		RAISE EXCEPTION 'Topology upgrade removed the stale topology catalog row';
	END IF;
END
$test$;
DELETE FROM topology.topology WHERE name = 'dropped_schema_test';
