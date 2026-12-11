-- Excluye cilindros en estado DEVUELTO del KPI total del Libro de cilindros.
-- Si el listado filtra explícitamente por estado, el resumen conserva ese filtro.
-- Idempotente: no vuelve a modificar una función que ya contiene esta regla.
BEGIN;

DO $mig$
DECLARE
    v_ancla CONSTANT text := '''total'', COUNT(*)';
    v_reemplazo CONSTANT text := '''total'', COUNT(*) FILTER (WHERE p_id_estado_balon IS NOT NULL OR eb.nombre IS DISTINCT FROM ''DEVUELTO'')';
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

    IF position('eb.nombre IS DISTINCT FROM ''DEVUELTO''' IN v_def) > 0 THEN
        RETURN;
    END IF;

    IF position(v_ancla IN v_def) = 0 THEN
        RAISE EXCEPTION 'bal_listar_balones tiene otro cuerpo: aplicar funciones/balones/bal_listar_balones.sql';
    END IF;

    v_def := replace(v_def, v_ancla, v_reemplazo);
    EXECUTE v_def;
END;
$mig$;

COMMIT;
