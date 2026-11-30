SELECT topology.createTopology('upgrade_test');

-- Create some TopoGeometry data
CREATE TABLE upgrade_test.feature(id serial primary key);
SELECT topology.AddTopoGeometryColumn('upgrade_test', 'upgrade_test', 'feature', 'tg', 'linear');
INSERT INTO upgrade_test.feature(tg) SELECT topology.toTopoGeom('LINESTRING(0 0, 10 0)', 'upgrade_test', 1);
-- The old upgrade helper turns a NULL composite into a non-NULL row of NULL fields.
INSERT INTO upgrade_test.feature(tg) VALUES (NULL);
CREATE INDEX upgrade_test_feature_tg_id_idx ON upgrade_test.feature ( id(tg) );

-- Exercise installation on an existing topology on same-version upgrades too.
DROP TRIGGER IF EXISTS edge_data_sync_links ON upgrade_test.edge_data;
SELECT topology.AddEdge('upgrade_test', 'LINESTRING(0 1, 10 1)');

-- Recreate a legacy TopoGeometry descriptor and values for the upgrade helper.

-- Expression indexes depend on the composite attribute number and must be
-- rebuilt when the integer id attribute is replaced by bigint.
CREATE TABLE upgrade_test.expression_index AS
SELECT tg FROM upgrade_test.feature WHERE tg IS NOT NULL;
CREATE INDEX expression_index_tg_id_idx
ON upgrade_test.expression_index (((tg).id));

-- Preserve the current values, then recreate the pre-3.6 integer composite
-- layout and a row written with that layout for the upgrade test.
ALTER TABLE upgrade_test.feature
  ADD COLUMN old_topology_id integer,
  ADD COLUMN old_layer_id integer,
  ADD COLUMN old_id bigint,
  ADD COLUMN old_type integer,
  ADD COLUMN old_tg_is_null boolean;
UPDATE upgrade_test.feature SET
  old_topology_id = (tg).topology_id,
  old_layer_id = (tg).layer_id,
  old_id = (tg).id,
  old_type = (tg).type,
  old_tg_is_null = pg_catalog.pg_column_size(tg) IS NULL;
DROP INDEX upgrade_test.upgrade_test_feature_tg_id_idx;
ALTER TABLE upgrade_test.feature DROP COLUMN tg;
UPDATE pg_catalog.pg_attribute a
SET atttypid = 'integer'::regtype, attlen = 4, attbyval = true, attalign = 'i'
FROM pg_catalog.pg_type t
WHERE t.typname = 'topogeometry' AND t.typnamespace = 'topology'::regnamespace
  AND a.attrelid = t.typrelid AND a.attname = 'id';
ALTER TYPE topology.topogeometry ADD ATTRIBUTE upgrade_cache_flush bigint;
ALTER TYPE topology.topogeometry DROP ATTRIBUTE upgrade_cache_flush;
ALTER TABLE upgrade_test.feature ADD COLUMN tg topology.topogeometry;
UPDATE upgrade_test.feature SET tg = CASE WHEN old_tg_is_null THEN NULL
  ELSE ROW(old_topology_id, old_layer_id, old_id::integer, old_type)::topology.topogeometry
END;

CREATE FUNCTION upgrade_test.reject_topogeometry_upgrade_trigger()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
	RAISE EXCEPTION 'application trigger fired during TopoGeometry migration';
END;
$$;
CREATE TRIGGER topogeometry_upgrade_lock_check
BEFORE UPDATE OF tg ON upgrade_test.feature
FOR EACH ROW EXECUTE FUNCTION upgrade_test.reject_topogeometry_upgrade_trigger();

CREATE TABLE upgrade_test.topogeometry_upgrade_audit(k integer NOT NULL);
CREATE FUNCTION upgrade_test.audit_topogeometry_upgrade()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
	INSERT INTO upgrade_test.topogeometry_upgrade_audit VALUES (NEW.k);
	RETURN NEW;
END;
$$;

CREATE TABLE upgrade_test.generated_carrier_parent(k integer PRIMARY KEY);
INSERT INTO upgrade_test.generated_carrier_parent
SELECT id FROM upgrade_test.feature;
CREATE TABLE upgrade_test.generated_carrier(
	k integer PRIMARY KEY,
	parent_k integer REFERENCES upgrade_test.generated_carrier_parent(k),
	tg topology.topogeometry
);
INSERT INTO upgrade_test.generated_carrier(k, parent_k, tg)
SELECT id, id, tg FROM upgrade_test.feature;
CREATE TRIGGER topogeometry_upgrade_audit
AFTER UPDATE OF tg ON upgrade_test.generated_carrier
FOR EACH ROW EXECUTE FUNCTION upgrade_test.audit_topogeometry_upgrade();

-- The upgrade guard must also find carriers nested inside a user composite.
CREATE TYPE upgrade_test.nested_topogeometry AS (tg topology.topogeometry);
CREATE TABLE upgrade_test.nested_generated_carrier(
	k integer PRIMARY KEY,
	payload upgrade_test.nested_topogeometry
);
INSERT INTO upgrade_test.nested_generated_carrier(k, payload)
SELECT id, ROW(tg)::upgrade_test.nested_topogeometry
FROM upgrade_test.feature;

-- PostgreSQL 17 can reparse the stored expressions during the normal upgrade.
SELECT pg_catalog.current_setting('server_version_num')::integer >= 170000 AS pg17_or_newer \gset
\if :pg17_or_newer
ALTER TABLE upgrade_test.generated_carrier ADD COLUMN tg_id bigint
	GENERATED ALWAYS AS ((tg).id) STORED;
ALTER TABLE upgrade_test.nested_generated_carrier ADD COLUMN tg_id bigint
	GENERATED ALWAYS AS (((payload).tg).id) STORED;
CREATE INDEX generated_carrier_tg_id_idx ON upgrade_test.generated_carrier(tg_id);
\endif

CREATE TABLE upgrade_test.force_rls_carrier(
	k integer PRIMARY KEY,
	expected_id bigint,
	tg topology.topogeometry
);
INSERT INTO upgrade_test.force_rls_carrier(k, expected_id, tg)
SELECT id, old_id, tg FROM upgrade_test.feature;
ALTER TABLE upgrade_test.force_rls_carrier ENABLE ROW LEVEL SECURITY;
ALTER TABLE upgrade_test.force_rls_carrier FORCE ROW LEVEL SECURITY;
CREATE POLICY hide_even_carrier_rows ON upgrade_test.force_rls_carrier
USING (k % 2 = 1) WITH CHECK (k % 2 = 1);

CREATE TABLE upgrade_test.default_carrier(
	k integer,
	tg topology.topogeometry DEFAULT ROW(1, 1, 1, 1)::topology.topogeometry
);

CREATE SEQUENCE upgrade_test.volatile_default_sequence START WITH 100;
CREATE TABLE upgrade_test.volatile_default_carrier(
	k integer,
	tg topology.topogeometry DEFAULT ROW(
		1, 1,
		nextval('upgrade_test.volatile_default_sequence'::regclass)::integer,
		1
	)::topology.topogeometry
);
CREATE TABLE upgrade_test.volatile_default_expression_before(expression text NOT NULL);
INSERT INTO upgrade_test.volatile_default_expression_before
SELECT pg_catalog.pg_get_expr(ad.adbin, ad.adrelid)
FROM pg_catalog.pg_attrdef AS ad
WHERE ad.adrelid = 'upgrade_test.volatile_default_carrier'::regclass;
INSERT INTO upgrade_test.volatile_default_carrier(k) VALUES (1);

-- Create some TopoGeometry data
CREATE TABLE upgrade_test.domain_test(a topology.topoelement, b topology.topoelementarray);
INSERT INTO upgrade_test.domain_test values (
  '{1,2}'::topology.topoelement,
  '{{2,3}}'::topology.topoelementarray
);

-- Rewriting domain columns during upgrade must not fire table-owned triggers.
CREATE TABLE upgrade_test.domain_trigger_audit(fired boolean NOT NULL);
CREATE TABLE upgrade_test.domain_trigger_carrier(val topology.topoelementarray);
INSERT INTO upgrade_test.domain_trigger_carrier
VALUES ('{{2,3}}'::topology.topoelementarray);
CREATE FUNCTION upgrade_test.record_domain_update()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO upgrade_test.domain_trigger_audit VALUES (true);
  RETURN NEW;
END;
$$;
CREATE TRIGGER domain_update_audit
AFTER UPDATE ON upgrade_test.domain_trigger_carrier
FOR EACH ROW EXECUTE FUNCTION upgrade_test.record_domain_update();

-- Stored generated domain columns must be refreshed without assigning to them.
CREATE TABLE upgrade_test.domain_generated_carrier (
  source topology.topoelementarray,
  val topology.topoelementarray
    GENERATED ALWAYS AS (source) STORED
);
INSERT INTO upgrade_test.domain_generated_carrier (source)
VALUES ('{{2,3}}'::topology.topoelementarray);

-- An unqualified pg_get_function_result(regprocedure) call in an upgrade
-- script can select this exact-match overload instead of the pg_catalog
-- function, whose argument is oid. Keep the overload harmless: record the
-- call and delegate to the intended function.
CREATE TABLE public.upgrade_test_pg_get_function_result_calls (
	call_count integer NOT NULL
);
INSERT INTO public.upgrade_test_pg_get_function_result_calls VALUES (0);

CREATE FUNCTION public.pg_get_function_result(function_oid regprocedure)
RETURNS text
LANGUAGE plpgsql
AS $$
BEGIN
	UPDATE public.upgrade_test_pg_get_function_result_calls
	SET call_count = call_count + 1;
	RETURN pg_catalog.pg_get_function_result(function_oid::oid);
END;
$$;

-- Simulate the pre-3.6.0 catalog state that needs the upgrade helper.
ALTER TABLE topology.topology DROP COLUMN IF EXISTS useslargeids;

-- This harmless overload records an unsafe function-resolution result.
CREATE TABLE public.upgrade_add_column_overload_marker (
	called boolean NOT NULL
);

CREATE FUNCTION public._postgis_add_column_to_table(
	table_name text,
	column_name text,
	data_type text,
	is_not_null boolean,
	default_value text,
	deprecated_in_version text
)
RETURNS void
LANGUAGE plpgsql
AS $marker$
BEGIN
	INSERT INTO public.upgrade_add_column_overload_marker VALUES (true);
END
$marker$;

-- Keep the callback harmless. The after-upgrade hook rejects any marker row.
CREATE TABLE upgrade_test.domain_constraint_callback (
	callback_name text NOT NULL
);

CREATE FUNCTION public.array_upper(bigint[], integer)
RETURNS integer
LANGUAGE plpgsql
SECURITY INVOKER
AS $callback$
BEGIN
	INSERT INTO upgrade_test.domain_constraint_callback VALUES ('array_upper');
	RETURN pg_catalog.array_upper($1, $2);
END
$callback$;

CREATE FUNCTION public.array_lower(bigint[], integer)
RETURNS integer
LANGUAGE plpgsql
SECURITY INVOKER
AS $callback$
BEGIN
	INSERT INTO upgrade_test.domain_constraint_callback VALUES ('array_lower');
	RETURN pg_catalog.array_lower($1, $2);
END
$callback$;

-- Simulate a stale topology catalog row after its schema was removed.
CREATE SCHEMA dropped_schema_test;
INSERT INTO topology.topology (name, srid, precision, hasz)
VALUES ('dropped_schema_test', 0, 0, false);
DROP SCHEMA dropped_schema_test CASCADE;

-- Inherited carriers must be refreshed through their parent without a
-- duplicate ALTER TABLE on each inherited child.
CREATE TABLE upgrade_test.inherited_parent(
	id integer, label text DEFAULT 'kept', tg topology.topogeometry);
CREATE TABLE upgrade_test.inherited_child_a(extra text)
	INHERITS (upgrade_test.inherited_parent);
CREATE TABLE upgrade_test.inherited_child_b(extra integer)
	INHERITS (upgrade_test.inherited_parent);
INSERT INTO upgrade_test.inherited_parent(id,tg)
	SELECT 101,tg FROM upgrade_test.feature WHERE id=1;
INSERT INTO upgrade_test.inherited_child_a(id,extra,tg)
	SELECT 102,'child a',tg FROM upgrade_test.feature WHERE id=1;
INSERT INTO upgrade_test.inherited_child_b(id,extra,tg)
	SELECT 103,103,tg FROM upgrade_test.feature WHERE id=1;

-- Exercise refusal only when this hook runs against an older installed
-- extension version. Install checks also source this hook without an upgrade.
SELECT pg_catalog.current_setting('server_version_num')::integer < 170000
	AND (SELECT count(*) = 2 AND pg_catalog.bool_and(e.extversion <> a.default_version)
		FROM pg_catalog.pg_extension AS e
		JOIN pg_catalog.pg_available_extensions AS a ON a.name = e.extname
		WHERE e.extname IN ('postgis', 'postgis_topology'))
	AS test_legacy_generated_column_refusal \gset
\if :test_legacy_generated_column_refusal
ALTER TABLE upgrade_test.generated_carrier ADD COLUMN tg_id bigint
	GENERATED ALWAYS AS ((tg).id) STORED;
ALTER TABLE upgrade_test.nested_generated_carrier ADD COLUMN tg_id bigint
	GENERATED ALWAYS AS (((payload).tg).id) STORED;
CREATE INDEX generated_carrier_tg_id_idx ON upgrade_test.generated_carrier(tg_id);

DO $upgrade_generated$
DECLARE
	message text;
	hint text;
	state text;
	topology_version text;
	topology_version_before text;
	postgis_version_before text;
BEGIN
	SELECT extversion INTO topology_version_before FROM pg_catalog.pg_extension
	WHERE extname = 'postgis_topology';
	SELECT extversion INTO postgis_version_before FROM pg_catalog.pg_extension
	WHERE extname = 'postgis';
	BEGIN
		ALTER EXTENSION postgis_topology UPDATE;
	EXCEPTION WHEN SQLSTATE '55000' THEN
		GET STACKED DIAGNOSTICS
			state = RETURNED_SQLSTATE,
			message = MESSAGE_TEXT,
			hint = PG_EXCEPTION_HINT;
	END;
	IF state IS DISTINCT FROM '55000'
		OR message IS DISTINCT FROM 'Cannot upgrade TopoGeometry while stored generated columns depend on it: upgrade_test.generated_carrier.tg_id, upgrade_test.nested_generated_carrier.tg_id'
		OR hint IS DISTINCT FROM 'Drop the listed generated columns, run the upgrade, then add them again; their values will be recomputed.' THEN
		RAISE EXCEPTION 'Unexpected generated-column upgrade refusal (SQLSTATE %, message %, hint %)', state, message, hint;
	END IF;
	SELECT extversion INTO topology_version FROM pg_catalog.pg_extension
	WHERE extname = 'postgis_topology';
	IF topology_version IS DISTINCT FROM topology_version_before
		OR (SELECT extversion FROM pg_catalog.pg_extension WHERE extname = 'postgis')
			IS DISTINCT FROM postgis_version_before
		OR (SELECT atttypid FROM pg_catalog.pg_attribute
			WHERE attrelid = (SELECT typrelid FROM pg_catalog.pg_type
				WHERE oid = 'topology.topogeometry'::regtype)
			  AND attname = 'id') <> 'integer'::regtype THEN
		RAISE EXCEPTION 'Generated-column refusal changed extension or type state';
	END IF;
	IF EXISTS (
		SELECT 1 FROM upgrade_test.generated_carrier
		WHERE tg_id IS DISTINCT FROM (tg).id
	) OR EXISTS (
		SELECT 1 FROM upgrade_test.nested_generated_carrier
		WHERE tg_id IS DISTINCT FROM ((payload).tg).id
	) THEN
		RAISE EXCEPTION 'Generated-column refusal changed carrier values';
	END IF;
END
$upgrade_generated$;
ALTER TABLE upgrade_test.generated_carrier DROP COLUMN tg_id;
ALTER TABLE upgrade_test.nested_generated_carrier DROP COLUMN tg_id;
\endif
