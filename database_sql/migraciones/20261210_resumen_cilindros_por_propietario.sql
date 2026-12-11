-- Libro de cilindros: conteo de cilindros de EMPRESA (Oxígeno Sarita) y de PLANTA
-- (proveedores) en el resumen de bal_listar_balones. Respeta los filtros del listado.
--  * Solo agrega las claves 'empresa' y 'planta'; el resto de la función queda como
--    esté en la base (no se reemplaza el cuerpo completo). Firma sin cambios.
-- Idempotente: si ya tiene los conteos, no hace nada.
BEGIN;

DO $mig$
DECLARE
    v_ancla CONSTANT text := '''en_almacen'', COUNT(*) FILTER (WHERE eb.nombre = ''DISPONIBLE'')';
    v_ancla_from CONSTANT text := '(INTO v_total, v_resumen\s+FROM bal_balon b)';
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

    IF position('prop.nombre = ''EMPRESA''' IN v_def) > 0 THEN
        RETURN;
    END IF;

    IF position(v_ancla IN v_def) = 0 OR v_def !~ v_ancla_from THEN
        RAISE EXCEPTION 'bal_listar_balones tiene otro cuerpo: aplicar funciones/balones/bal_listar_balones.sql';
    END IF;

    v_def := replace(
        v_def,
        v_ancla,
        v_ancla
        || E',\n            ''empresa'', COUNT(*) FILTER (WHERE prop.nombre = ''EMPRESA'')'
        || E',\n            ''planta'', COUNT(*) FILTER (WHERE prop.nombre = ''PLANTA'')'
    );
    v_def := regexp_replace(
        v_def,
        v_ancla_from,
        E'\\1\n    LEFT JOIN gen_lista_opciones prop ON b.id_propietario = prop.id'
    );

    EXECUTE v_def;
END;
$mig$;

COMMIT;
