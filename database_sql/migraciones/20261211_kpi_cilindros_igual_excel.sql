-- Libro de cilindros: las tarjetas cuentan lo mismo que el Excel (bal_reporte_balones_propietario).
--  * Total, empresa y planta excluyen DADO_DE_BAJA y ROBO, y sí cuentan DEVUELTO.
--  * Si el listado filtra por estado o por "solo bajas", las tarjetas respetan ese filtro.
--  * "En almacén" no cambia (cilindros DISPONIBLE).
-- Reemplaza la regla de 20261210_kpi_excluir_devuelto.sql: no volver a ejecutar esa después de esta.
-- Solo cambia el resumen; el resto de la función queda como esté en la base. Firma sin cambios.
-- Idempotente: si ya tiene esta regla, no hace nada. REQUIERE las dos migraciones 20261210 de bal_listar_balones.
BEGIN;

SET LOCAL lock_timeout = '5s';

DO $mig$
DECLARE
    v_regla CONSTANT text := '(p_id_estado_balon IS NOT NULL OR p_solo_bajas IS TRUE OR COALESCE(eb.nombre, '''') NOT IN (''DADO_DE_BAJA'', ''ROBO''))';
    v_re_total CONSTANT text := '''total'', COUNT\(\*\) FILTER \(\s*WHERE p_id_estado_balon IS NOT NULL\s+OR eb\.nombre IS DISTINCT FROM ''DEVUELTO''\s*\)';
    v_empresa CONSTANT text := '''empresa'', COUNT(*) FILTER (WHERE prop.nombre = ''EMPRESA'')';
    v_planta CONSTANT text := '''planta'', COUNT(*) FILTER (WHERE prop.nombre = ''PLANTA'')';
    v_def text;
BEGIN
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p
    WHERE p.proname = 'bal_listar_balones'
      AND p.pronamespace = 'public'::regnamespace
      AND p.pronargs = 18;

    IF v_def IS NULL THEN
        RAISE EXCEPTION 'No existe bal_listar_balones con 18 parámetros';
    END IF;

    IF position(v_regla IN v_def) > 0 THEN
        RETURN;
    END IF;

    IF v_def !~ v_re_total OR position(v_empresa IN v_def) = 0 OR position(v_planta IN v_def) = 0 THEN
        RAISE EXCEPTION 'bal_listar_balones tiene otro resumen: aplicar antes las migraciones 20261210 o revisar a mano';
    END IF;

    v_def := regexp_replace(v_def, v_re_total, '''total'', COUNT(*) FILTER (WHERE ' || v_regla || ')');
    v_def := replace(v_def, v_empresa, '''empresa'', COUNT(*) FILTER (WHERE prop.nombre = ''EMPRESA'' AND ' || v_regla || ')');
    v_def := replace(v_def, v_planta, '''planta'', COUNT(*) FILTER (WHERE prop.nombre = ''PLANTA'' AND ' || v_regla || ')');

    EXECUTE v_def;
END;
$mig$;

COMMIT;
