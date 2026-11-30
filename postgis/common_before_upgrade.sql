-- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
--
--
-- PostGIS - Spatial Types for PostgreSQL
-- http://postgis.net
--
-- Copyright (C) 2011-2012 Sandro Santilli <strk@kbt.io>
-- Copyright (C) 2010-2013 Regina Obe <lr@pcorp.us>
-- Copyright (C) 2009      Paul Ramsey <pramsey@cleverelephant.ca>
--
-- This is free software; you can redistribute and/or modify it under
-- the terms of the GNU General Public Licence. See the COPYING file.
--
-- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -
--
-- This file contains utility functions for use by upgrade scripts
-- Changes to this file affect *upgrade*.sql script.
--
-- - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - - -

--
-- Helper function to drop functions when they match the full signature
--
-- Requires name and __exact arguments__ as extracted from pg_catalog.pg_get_function_arguments
-- You can extract the old function arguments using a query like:
--
--  SELECT pg_get_function_arguments('st_intersection(geometry,geometry,float8)'::regprocedure);
--
-- Or:
--
--  SELECT pg_get_function_arguments(oid) as args
--  FROM pg_catalog.pg_proc
--  WHERE proname = 'st_asgeojson'
--
CREATE OR REPLACE FUNCTION _postgis_drop_function_by_identity(
	function_name text,
	function_arguments text,
	deprecated_in_version text
) RETURNS void AS $$
DECLARE
	sql text;
	postgis_namespace OID;
	matching_function pg_catalog.pg_proc;
	detail TEXT;
	deprecated_suffix TEXT := pg_catalog.concat('_deprecated_by_postgis_', deprecated_in_version);
  deprecated_suffix_len INT := pg_catalog.length(deprecated_suffix);
BEGIN

	-- Fetch install namespace for PostGIS.
	--
	-- Anchor on the geometry type, not on a bare function name: the base form
	-- of CREATE TYPE is superuser only, so an ordinary user cannot plant a
	-- decoy, while anyone holding CREATE on a schema could define
	-- postgis_full_version() there and have this pick their schema instead.
	SELECT t.typnamespace
	FROM pg_catalog.pg_type t
	JOIN pg_catalog.pg_proc i ON i.oid = t.typinput
	JOIN pg_catalog.pg_language l ON l.oid = i.prolang
	WHERE t.typname = 'geometry'
	  AND t.typtype = 'b'
	  AND l.lanname = 'c'
	ORDER BY pg_catalog.pg_type_is_visible(t.oid) DESC, t.oid
	LIMIT 1
	INTO postgis_namespace;

	-- Find a function matching the given signature
	SELECT *
	FROM pg_catalog.pg_proc p
	WHERE pronamespace = postgis_namespace
	AND p.proname ILIKE function_name
	AND pg_catalog.pg_function_is_visible(p.oid)
	AND pg_catalog.pg_get_function_identity_arguments(p.oid) ILIKE function_arguments
	INTO matching_function;

	IF matching_function.oid IS NOT NULL THEN
		sql := pg_catalog.format('ALTER FUNCTION %s RENAME TO %I',
			matching_function.oid::regprocedure,
			--limit to 63 characters
			pg_catalog.concat(pg_catalog.left(matching_function.proname,63-deprecated_suffix_len), deprecated_suffix)
		);
		RAISE DEBUG 'SQL query: %', sql;
		BEGIN
			EXECUTE sql;
		EXCEPTION
			WHEN OTHERS THEN
				GET STACKED DIAGNOSTICS detail := PG_EXCEPTION_DETAIL;
				RAISE EXCEPTION 'Could not rename deprecated function %, got % (%)',
					matching_function, SQLERRM, SQLSTATE
				USING DETAIL = detail;
		END;
	END IF;

END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION _postgis_drop_cast_by_types(
  sourcetype text,
	targettype text,
	deprecated_in_version text
) RETURNS void AS $$
DECLARE
	sql text;
	detail TEXT;
	cast_source TEXT;
	cast_target TEXT;
	new_name TEXT;
BEGIN
	-- Check if the cast exists
	BEGIN
		SELECT castsource::pg_catalog.regtype::text, casttarget::pg_catalog.regtype::text
		INTO STRICT cast_source, cast_target
		FROM pg_catalog.pg_cast
    WHERE castsource::pg_catalog.regtype::text ILIKE sourcetype
		AND casttarget::pg_catalog.regtype::text ILIKE targettype;
	EXCEPTION
	WHEN NO_DATA_FOUND THEN
		RAISE DEBUG 'Deprecated cast (topology.% as %) does not exist', sourcetype, targettype;
		RETURN;
	WHEN others THEN
		GET STACKED DIAGNOSTICS detail := PG_EXCEPTION_DETAIL;
		RAISE WARNING 'Could not check deprecated cast (% as %) existence, got % (%), assuming it does not exist',
			sourcetype, targettype, SQLERRM, SQLSTATE
		USING DETAIL = detail;
		RETURN;
	END;

	new_name := pg_catalog.concat(cast_source, '_', cast_target);
	sql := pg_catalog.format(
		'DROP CAST IF EXISTS (topology.%s AS %s)',
		cast_source,
		cast_target
	);
  RAISE DEBUG 'SQL: %', sql;
	EXECUTE sql;

END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION _postgis_drop_function_by_signature(
  function_signature text,
  deprecated_in_version text
) RETURNS void AS $$
DECLARE
	sql text;
	detail TEXT;
	newname TEXT;
	proc RECORD;
	deprecated_suffix TEXT := '_deprecated_by_postgis_' || deprecated_in_version;
	deprecated_suffix_len INT := pg_catalog.length(deprecated_suffix);
BEGIN

	-- Check if the deprecated function exists
	BEGIN

		SELECT *
		FROM pg_catalog.pg_proc
		WHERE oid = function_signature::regprocedure
		INTO STRICT proc;

	EXCEPTION
	WHEN NO_DATA_FOUND OR UNDEFINED_FUNCTION OR UNDEFINED_OBJECT THEN
		RAISE DEBUG 'Deprecated function % does not exist', function_signature;
		RETURN;
	WHEN others THEN
		GET STACKED DIAGNOSTICS detail := PG_EXCEPTION_DETAIL;
		RAISE WARNING 'Could not check deprecated function % existence, got % (%), assuming it does not exist',
			function_signature, SQLERRM, SQLSTATE
		USING DETAIL = detail;
		RETURN;
	END;

	sql := pg_catalog.format(
		'ALTER FUNCTION %s RENAME TO %I',
		proc.oid::regprocedure,
		-- limit to 63 characters
		pg_catalog.concat(pg_catalog.left(proc.proname,63-deprecated_suffix_len), deprecated_suffix)
	);
	EXECUTE sql;

END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION _postgis_topology_upgrade_user_type_attribute(
  type_name text,
	attr_name text,
	old_attr_type text,
	new_attr_type text,
	deprecated_in_version text
) RETURNS void AS $$
DECLARE
	sql text;
	detail TEXT;
	tmp text;
	prior_replication_role text;
	prior_row_security text;
	num_updated integer;
	proc RECORD;
	carrier RECORD;
	index_row RECORD;
	index_def text;
	generated_row RECORD;
	default_row RECORD;
	backup_name text;
	type_oids oid[];
	index_defs text[];
	generated_rows jsonb;
	default_rows jsonb;
	carrier_rows jsonb;
	snapshot_tables jsonb := '{}'::jsonb;
	temp_attr_name TEXT := attr_name || '_tmp';
	colname text;
	lock_pass integer;
	excluded_columns text[] := ARRAY['attnum', 'attname', 'attrelid'];
BEGIN
	BEGIN
		-- Check if the attribute exists
		-- Get the attribute id and number of attributes (so we can reset relnatts after adding/deleting temp attribute)
		SELECT pg_type.typrelid attrelid, pg_class.relnatts, pg_attribute.attnum
		FROM pg_catalog.pg_type
			join pg_catalog.pg_class on pg_class.oid = pg_type.typrelid
			join pg_catalog.pg_attribute on pg_attribute.attrelid = pg_class.oid
			join pg_catalog.pg_type as pg_attr_type on pg_attr_type.oid = pg_attribute.atttypid
		where pg_type.typname::regtype::text ILIKE type_name
		and pg_type.typnamespace::regnamespace::text = 'topology'
		and attname::text ILIKE attr_name
		and pg_attr_type.typname::regtype::text ILIKE old_attr_type
		INTO STRICT proc;

	EXCEPTION
	WHEN NO_DATA_FOUND THEN
		RAISE DEBUG 'Deprecated type (topology.% with attribute %(%)) does not exist', type_name, attr_name, old_attr_type;
		RETURN;
	WHEN others THEN
		GET STACKED DIAGNOSTICS detail := PG_EXCEPTION_DETAIL;
		RAISE WARNING 'Could not check deprecated type (topology.% with attribute %(%)) existence, got % (%), assuming it does not exist',
			type_name, attr_name, old_attr_type, SQLERRM, SQLSTATE
		USING DETAIL = detail;
		RETURN;
	END;

	IF type_name = 'topogeometry' AND attr_name = 'id'
		AND old_attr_type = 'integer' AND new_attr_type = 'bigint' THEN

		-- Scan, lock carriers, take the type lock, then rescan after concurrent
		-- type DDL has drained. This keeps the recursive type query in one place.
		FOR lock_pass IN 1..2 LOOP
		WITH RECURSIVE contained_types(type_oid) AS (
			SELECT 'topology.topogeometry'::regtype::oid
			UNION
			SELECT contained.oid
			FROM contained_types AS current_type
			JOIN pg_catalog.pg_type AS contained
				ON contained.typbasetype = current_type.type_oid
				OR contained.typelem = current_type.type_oid
				OR (contained.typrelid <> 0 AND EXISTS (
					SELECT 1
					FROM pg_catalog.pg_attribute AS member
					WHERE member.attrelid = contained.typrelid
					  AND member.atttypid = current_type.type_oid
					  AND member.attnum > 0 AND NOT member.attisdropped))
		)
		SELECT pg_catalog.array_agg(type_oid) INTO type_oids FROM contained_types;
		-- Lock ordinary heap carriers in OID order before the type lock. Partition
		-- children are heaps too and need their own row locks for CTID snapshots.
		FOR carrier IN
			SELECT DISTINCT c.oid, n.nspname, c.relname, c.relkind, c.relispartition
			FROM pg_catalog.pg_class AS c
			JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
			JOIN pg_catalog.pg_attribute AS a ON a.attrelid = c.oid
			JOIN pg_catalog.unnest(type_oids) AS contained(type_oid)
				ON contained.type_oid = a.atttypid
			WHERE c.relkind = 'r'
			  AND a.attnum > 0 AND NOT a.attisdropped
			ORDER BY c.oid
		LOOP
			EXECUTE pg_catalog.format(
				'LOCK TABLE ONLY %I.%I IN ACCESS EXCLUSIVE MODE',
				carrier.nspname, carrier.relname);
		END LOOP;
		IF lock_pass = 1 THEN
			-- LOCK TABLE rejects composite types; this paired no-op attribute
			-- change obtains their AccessExclusiveLock before the final rescan.
			EXECUTE pg_catalog.format(
				'ALTER TYPE topology.%I ADD ATTRIBUTE pgis_upgrade_cache_flush boolean',
				type_name);
			EXECUTE pg_catalog.format(
				'ALTER TYPE topology.%I DROP ATTRIBUTE pgis_upgrade_cache_flush',
				type_name);
		END IF;
		END LOOP;
		IF pg_catalog.current_setting('server_version_num')::integer < 170000 THEN
			-- Reject hand-transplanting expression trees and dependency rows: catalog
			-- dependencies are too risky to reconstruct during an extension upgrade.
			SELECT pg_catalog.string_agg(
				pg_catalog.format('%I.%I.%I', n.nspname, c.relname, a.attname),
				', ' ORDER BY n.nspname, c.relname, a.attnum)
			INTO detail
			FROM pg_catalog.pg_attribute AS a
			JOIN pg_catalog.pg_class AS c ON c.oid = a.attrelid
			JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
			JOIN pg_catalog.pg_attrdef AS ad
				ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
			WHERE a.attgenerated = 's'
			  AND a.attnum > 0 AND NOT a.attisdropped
			  AND EXISTS (
				SELECT 1
				FROM pg_catalog.pg_attribute AS carrier_attribute
				JOIN pg_catalog.unnest(type_oids) AS contained(type_oid)
					ON contained.type_oid = carrier_attribute.atttypid
				WHERE carrier_attribute.attrelid = a.attrelid
				  AND carrier_attribute.attnum > 0
				  AND NOT carrier_attribute.attisdropped);
			IF detail IS NOT NULL THEN
				RAISE EXCEPTION 'Cannot upgrade TopoGeometry while stored generated columns depend on it: %', detail
					USING ERRCODE = 'object_not_in_prerequisite_state',
						HINT = 'Drop the listed generated columns, run the upgrade, then add them again; their values will be recomputed.';
			END IF;
		END IF;
		-- This shared inventory feeds both snapshot and rewrite passes. Materialized
		-- views are included for the later refresh, but do not have CTID snapshots.
		SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
			'oid', c.oid, 'nspname', n.nspname, 'relname', c.relname,
			'relkind', c.relkind)
			ORDER BY CASE WHEN c.relkind = 'm' THEN 2 ELSE 1 END, c.oid)
		INTO carrier_rows
		FROM pg_catalog.pg_class AS c
		JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
		WHERE c.relkind IN ('r', 'p', 'm')
		  AND EXISTS (
			SELECT 1 FROM pg_catalog.pg_attribute AS a
			JOIN pg_catalog.unnest(type_oids) AS contained(type_oid)
				ON contained.type_oid = a.atttypid
			WHERE a.attrelid = c.oid
			  AND a.attnum > 0 AND NOT a.attisdropped);

		SELECT pg_catalog.array_agg(pg_catalog.pg_get_indexdef(idx.oid)) INTO index_defs
		FROM pg_catalog.pg_depend AS d
		JOIN pg_catalog.pg_class AS idx ON idx.oid = d.objid
		WHERE d.classid = 'pg_catalog.pg_class'::regclass
		  AND d.objsubid = 0
		  AND d.refclassid = 'pg_catalog.pg_class'::regclass
		  AND d.refobjid = proc.attrelid
		  AND d.refobjsubid = proc.attnum
		  AND idx.relkind IN ('i', 'I')
		  AND NOT EXISTS (
			SELECT 1 FROM pg_catalog.pg_inherits AS inheritance
			WHERE inheritance.inhrelid = idx.oid)
		  AND NOT EXISTS (
			SELECT 1 FROM pg_catalog.pg_constraint AS con
			WHERE con.conindid = idx.oid);
		-- ALTER TYPE rewrites positional composite defaults using the old field
		-- type. Reparse the saved expressions after the new descriptor is ready;
		-- keep volatile calls in the expression rather than evaluating them now.
			SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
				'schema_name', n.nspname, 'relation_name', c.relname,
				'column_name', a.attname, 'default_expression',
				pg_catalog.pg_get_expr(ad.adbin, ad.adrelid))) INTO default_rows
			FROM pg_catalog.pg_attrdef AS ad
			JOIN pg_catalog.pg_attribute AS a
				ON a.attrelid = ad.adrelid AND a.attnum = ad.adnum
			JOIN pg_catalog.pg_class AS c ON c.oid = a.attrelid
			JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
			JOIN pg_catalog.pg_type AS t ON t.oid = a.atttypid
			JOIN pg_catalog.unnest(type_oids) AS contained(type_oid)
				ON contained.type_oid = a.atttypid
			WHERE t.typtype = 'c';
		SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
			'schema_name', n.nspname, 'relation_name', c.relname,
			'column_name', a.attname, 'expression',
			pg_catalog.pg_get_expr(ad.adbin, ad.adrelid))) INTO generated_rows
		FROM pg_catalog.pg_attrdef AS ad
		JOIN pg_catalog.pg_attribute AS a
			ON a.attrelid = ad.adrelid AND a.attnum = ad.adnum
		JOIN pg_catalog.pg_class AS c ON c.oid = a.attrelid
		JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
		WHERE a.attgenerated = 's'
		  AND EXISTS (
			SELECT 1
			FROM pg_catalog.pg_attribute AS carrier_attribute
			JOIN pg_catalog.unnest(type_oids) AS contained(type_oid)
				ON contained.type_oid = carrier_attribute.atttypid
			WHERE carrier_attribute.attrelid = a.attrelid
			  AND carrier_attribute.attnum > 0
			  AND NOT carrier_attribute.attisdropped);
		FOR index_row IN
			SELECT idx.oid, ns.nspname, idx.relname
			FROM pg_catalog.pg_depend AS d
			JOIN pg_catalog.pg_class AS idx ON idx.oid = d.objid
			JOIN pg_catalog.pg_namespace AS ns ON ns.oid = idx.relnamespace
			WHERE d.classid = 'pg_catalog.pg_class'::regclass
			  AND d.objsubid = 0
			  AND d.refclassid = 'pg_catalog.pg_class'::regclass
			  AND d.refobjid = proc.attrelid
			  AND d.refobjsubid = proc.attnum
			  AND idx.relkind IN ('i', 'I')
			  AND NOT EXISTS (
				SELECT 1 FROM pg_catalog.pg_inherits AS inheritance
				WHERE inheritance.inhrelid = idx.oid)
			  AND NOT EXISTS (
				SELECT 1 FROM pg_catalog.pg_constraint AS con
				WHERE con.conindid = idx.oid)
		LOOP
			EXECUTE pg_catalog.format('DROP INDEX %I.%I', index_row.nspname, index_row.relname);
		END LOOP;

		-- A TopoGeometry may be nested in domains, arrays, or composite values.
		-- Save every heap carrier in the shared inventory before its descriptor changes.
		FOR carrier IN
			SELECT * FROM pg_catalog.jsonb_to_recordset(COALESCE(carrier_rows, '[]'::jsonb))
			AS c(oid bigint, nspname text, relname text, relkind text)
		LOOP
			IF carrier.relkind IN ('r', 'p') THEN
				-- Snapshot by CTID while holding ACCESS EXCLUSIVE: it keeps each
				-- row tied to its saved values while the composite descriptor changes.
				SELECT string_agg(
					pg_catalog.format('%L, pg_catalog.to_jsonb(t.%I)', a.attname, a.attname),
					', ' ORDER BY a.attnum)
				INTO sql
				FROM pg_catalog.pg_attribute AS a
				JOIN pg_catalog.unnest(type_oids) AS contained(type_oid)
					ON contained.type_oid = a.atttypid
				WHERE a.attrelid = carrier.oid
				  AND a.attnum > 0 AND NOT a.attisdropped;
				LOOP
					backup_name := 'pgis_tgu_' || pg_catalog.md5(
						pg_catalog.random()::text || pg_catalog.clock_timestamp()::text ||
						pg_catalog.pg_backend_pid()::text || carrier.oid::text);
					EXIT WHEN pg_catalog.to_regclass(pg_catalog.format('topology.%I', backup_name)) IS NULL;
				END LOOP;
				-- Ordinary tables work in the security-restricted upgrade context;
				-- the transaction drops them on success or failure, at the cost of
				-- writing these snapshots to WAL once more. Their create and drop
				-- stay in this transaction, so concurrent pg_dump and FOR ALL TABLES
				-- publication see neither the tables nor their rows.
				EXECUTE pg_catalog.format(
					'CREATE TABLE topology.%I AS '
					'SELECT t.ctid AS row_ctid, pg_catalog.jsonb_build_object(%s) AS row_values '
					'FROM ONLY %I.%I AS t', backup_name, sql,
					carrier.nspname, carrier.relname);
				snapshot_tables := snapshot_tables || pg_catalog.jsonb_build_object(carrier.oid::text, backup_name);
			END IF;
		END LOOP;
		-- Keep the attribute number stable: appending a replacement changes the
		-- meaning of positional composite defaults and stored expression trees.
		UPDATE pg_catalog.pg_attribute AS old_attribute
		SET atttypid = new_type.oid,
			attlen = new_type.typlen,
			attbyval = new_type.typbyval,
			attalign = new_type.typalign,
			attstorage = new_type.typstorage,
			attndims = 0,
			atttypmod = -1,
			attcollation = new_type.typcollation
		FROM pg_catalog.pg_type AS new_type
		WHERE old_attribute.attrelid = proc.attrelid
		  AND old_attribute.attnum = proc.attnum
		  AND new_type.oid = 'pg_catalog.int8'::regtype;
		IF NOT FOUND THEN
			RAISE EXCEPTION 'Could not change %.% attribute type in place',
				type_name, attr_name;
		END IF;
		-- Refresh the composite descriptor before reparsing generated expressions.
		EXECUTE pg_catalog.format(
			'ALTER TYPE topology.%I ADD ATTRIBUTE pgis_upgrade_cache_flush boolean',
			type_name);
		EXECUTE pg_catalog.format(
			'ALTER TYPE topology.%I DROP ATTRIBUTE pgis_upgrade_cache_flush',
			type_name);
		-- Refresh carrier row descriptors after changing the member type. This
		-- metadata-only add/drop keeps generated-column dependencies and CTIDs
		-- intact while invalidating cached composite row layouts. Inheritance
		-- children are skipped because ALTER TABLE on the root refreshes them.
		FOR carrier IN
			SELECT DISTINCT c.oid, n.nspname, c.relname, c.relkind
			FROM pg_catalog.pg_class AS c
			JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
			JOIN pg_catalog.pg_attribute AS a ON a.attrelid = c.oid
			JOIN pg_catalog.unnest(type_oids) AS contained(type_oid)
				ON contained.type_oid = a.atttypid
			WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition
			  AND a.attnum > 0 AND NOT a.attisdropped
			  AND NOT EXISTS (
				SELECT 1
				FROM pg_catalog.pg_inherits AS inheritance
				JOIN pg_catalog.pg_attribute AS parent_attribute
				  ON parent_attribute.attrelid = inheritance.inhparent
				JOIN pg_catalog.unnest(type_oids) AS parent_type(type_oid)
				  ON parent_type.type_oid = parent_attribute.atttypid
				WHERE inheritance.inhrelid = c.oid
				  AND parent_attribute.attnum > 0
				  AND NOT parent_attribute.attisdropped)
			ORDER BY c.oid
		LOOP
			LOOP
				backup_name := 'pgis_tgu_' || pg_catalog.md5(
					pg_catalog.random()::text || pg_catalog.clock_timestamp()::text ||
					pg_catalog.pg_backend_pid()::text || carrier.oid::text);
				EXIT WHEN NOT EXISTS (
					SELECT 1 FROM pg_catalog.pg_attribute
					WHERE attrelid = carrier.oid AND attname = backup_name);
			END LOOP;
			EXECUTE pg_catalog.format(
				'ALTER TABLE %s %I.%I ADD COLUMN %I boolean',
				CASE WHEN carrier.relkind = 'p' OR EXISTS (
					SELECT 1 FROM pg_catalog.pg_inherits
					WHERE inhparent = carrier.oid) THEN '' ELSE 'ONLY' END,
				carrier.nspname, carrier.relname, backup_name);
			EXECUTE pg_catalog.format(
				'ALTER TABLE %s %I.%I DROP COLUMN %I',
				CASE WHEN carrier.relkind = 'p' OR EXISTS (
					SELECT 1 FROM pg_catalog.pg_inherits
					WHERE inhparent = carrier.oid) THEN '' ELSE 'ONLY' END,
				carrier.nspname, carrier.relname, backup_name);
		END LOOP;
		FOR generated_row IN
			SELECT * FROM pg_catalog.jsonb_to_recordset(COALESCE(generated_rows, '[]'::jsonb))
			AS g(schema_name text, relation_name text, column_name text, expression text)
		LOOP
			IF pg_catalog.current_setting('server_version_num')::integer >= 170000 THEN
				EXECUTE pg_catalog.format(
					'ALTER TABLE %I.%I ALTER COLUMN %I SET EXPRESSION AS (%s)',
					generated_row.schema_name, generated_row.relation_name,
					generated_row.column_name, generated_row.expression);
			END IF;
		END LOOP;

		-- Suppress application row triggers only during internal rewriting;
		-- migration DDL and its event triggers must remain visible to the caller.
		prior_replication_role := pg_catalog.current_setting('session_replication_role');
		prior_row_security := pg_catalog.current_setting('row_security');
		PERFORM pg_catalog.set_config('session_replication_role', 'replica', true);
		PERFORM pg_catalog.set_config('row_security', 'off', true);
		-- Reuse the same carrier inventory; materialized views are refreshed last,
		-- while table rows are restored from their CTID snapshots.
		FOR carrier IN
			SELECT * FROM pg_catalog.jsonb_to_recordset(COALESCE(carrier_rows, '[]'::jsonb))
			AS c(oid bigint, nspname text, relname text, relkind text)
		LOOP
			IF carrier.relkind = 'm' THEN
				EXECUTE pg_catalog.format(
					'REFRESH MATERIALIZED VIEW %I.%I',
					carrier.nspname, carrier.relname);
			ELSE
				SELECT string_agg(
					pg_catalog.format(
						'%I = (pg_catalog.jsonb_populate_record(NULL::%I.%I, b.row_values)).%I',
						a.attname, carrier.nspname, carrier.relname, a.attname),
					', ' ORDER BY a.attnum)
				INTO sql
				FROM pg_catalog.pg_attribute AS a
				JOIN pg_catalog.unnest(type_oids) AS contained(type_oid)
					ON contained.type_oid = a.atttypid
				WHERE a.attrelid = carrier.oid
				  AND a.attnum > 0 AND NOT a.attisdropped;
				EXECUTE pg_catalog.format(
					'UPDATE ONLY %I.%I AS t SET %s FROM topology.%I AS b WHERE t.ctid = b.row_ctid',
					carrier.nspname, carrier.relname, sql,
					snapshot_tables ->> carrier.oid::text);
			GET DIAGNOSTICS num_updated = ROW_COUNT;
			EXECUTE pg_catalog.format(
				'DROP TABLE topology.%I', snapshot_tables ->> carrier.oid::text);
			END IF;
		END LOOP;
		-- These transaction-local settings also roll back if any rewrite fails.
		PERFORM pg_catalog.set_config('row_security', prior_row_security, true);
		PERFORM pg_catalog.set_config('session_replication_role', prior_replication_role, true);

		FOR default_row IN
			SELECT * FROM pg_catalog.jsonb_to_recordset(COALESCE(default_rows, '[]'::jsonb))
			AS d(schema_name text, relation_name text, column_name text, default_expression text)
		LOOP
			EXECUTE pg_catalog.format(
				'ALTER TABLE %I.%I ALTER COLUMN %I SET DEFAULT %s',
				default_row.schema_name, default_row.relation_name,
				default_row.column_name, default_row.default_expression);
		END LOOP;

		FOREACH index_def IN ARRAY COALESCE(index_defs, ARRAY[]::text[])
		LOOP
			EXECUTE index_def;
		END LOOP;

		RAISE INFO 'Upgraded %.% from % to % with stored values rewritten',
			type_name, attr_name, old_attr_type, new_attr_type;
		RETURN;
	END IF;

	BEGIN
		-- Add a temporary attribute with the required type
		-- This is the cleanest way to ensure the type is valid and all constraints are met
		sql := pg_catalog.format(
			'ALTER TYPE topology.%s ADD ATTRIBUTE %s %s',
			type_name,
			temp_attr_name,
			new_attr_type
		);
		RAISE DEBUG 'SQL: %', sql;
		EXECUTE sql;

		-- Copy the attributes from the temp attribute to the existing attribute
		sql := 'UPDATE pg_attribute AS tgt SET ';

		BEGIN
			-- add in tgt = src assignments for the update
			SELECT pg_catalog.string_agg(pg_catalog.format('%I = src.%I', column_name, column_name), ', ')
			FROM information_schema.columns
			INTO tmp
			WHERE table_name = 'pg_attribute'
			AND column_name <> ALL (excluded_columns)
			AND column_name NOT LIKE 'oid%';
			sql := sql || tmp;

			-- add FROM/WHERE clause
			tmp := pg_catalog.format('tgt.attrelid = %s AND tgt.attname = %L AND src.attrelid = %s AND src.attname = %L',
				proc.attrelid,
				attr_name,
				proc.attrelid,
				temp_attr_name
			);
			sql := pg_catalog.concat(sql, ' FROM pg_attribute AS src WHERE ', tmp);

			RAISE DEBUG 'SQL: %', sql;
			EXECUTE sql;
		END;

		-- Delete temp attribute since we cannot alter the type
		sql := pg_catalog.format(
			'DELETE FROM pg_attribute WHERE attname = %L AND attrelid = %s',
			temp_attr_name,
			proc.attrelid
		);
		RAISE DEBUG 'SQL: %', sql;
		EXECUTE sql;

		-- Reset the number of attributes in pg_class else postgres will complain
		sql := pg_catalog.format(
				'UPDATE pg_class SET relnatts = %s WHERE oid = %s',
				proc.relnatts,
				proc.attrelid
		);
		RAISE DEBUG 'SQL: %', sql;
		EXECUTE sql;

		RAISE INFO 'Upgraded %.% from % to %', type_name, attr_name, old_attr_type, new_attr_type;
	EXCEPTION
	WHEN others THEN
		GET STACKED DIAGNOSTICS detail := PG_EXCEPTION_DETAIL;
		RAISE WARNING 'Could not modify %.% from % to %, got % (%)',
			type_name, attr_name, old_attr_type, new_attr_type, SQLERRM, SQLSTATE
		USING DETAIL = detail;
		RETURN;
	END;
END;
$$ LANGUAGE 'plpgsql';

-- Add useslargeids to topology
CREATE OR REPLACE FUNCTION _postgis_add_column_to_table(
  tab regclass,
	columnname name,
	data_type text,
	is_not_null BOOLEAN,
	default_value text,
	deprecated_in_version text
	) RETURNS void
AS $BODY$
DECLARE
	schemaname TEXT;
	tablename TEXT;
	default_clause TEXT := '';
	null_clause TEXT := '';
	sql text;
BEGIN
	-- Check if the table exists and get its schema and name
	SELECT n.nspname::text, c.relname::text INTO schemaname, tablename
  FROM pg_class c
  JOIN pg_namespace n ON c.relnamespace = n.oid
  WHERE c.oid = tab;

  IF NOT EXISTS(SELECT 1 FROM information_schema.columns
    WHERE table_schema=schemaname AND table_name=tablename AND column_name=columnname)
  THEN
		IF is_not_null THEN
			null_clause := 'NOT NULL';
		END IF;

		IF pg_catalog.LENGTH(default_value) > 0 THEN
			default_clause := 'DEFAULT ' || default_value;
		END IF;

		-- Add the column
		-- Postgres manages adding the column with default and not null correctly
		-- See https://www.postgresql.org/docs/current/sql-altertable.html
		sql := pg_catalog.format(
			'ALTER TABLE %s ADD COLUMN %s %s %s %s',
			tab::text,
			columnname,
			data_type,
			null_clause,
			default_clause
		);

		-- RAISE INFO 'SQL: %', sql;
		EXECUTE sql;


		RAISE INFO 'Modified % added %(%)', tab::text, columnname, data_type;
  END IF;
END;
$BODY$ LANGUAGE 'plpgsql';
