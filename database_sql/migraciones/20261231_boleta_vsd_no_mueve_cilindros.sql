-- Emitir boleta/factura desde una venta sin documento (VSD) ya no cambia el estado de sus cilindros
-- y hereda la entrega de la VSD.
--  * Antes: ven_crear_comprobante pasaba a PENDIENTE_ENVIO todo cilindro DISPONIBLE del comprobante,
--    también al convertir una VSD ya entregada cuyo cilindro había vuelto a almacén. Quedaba
--    reservado para un reparto inexistente (cilindro 694554, VSD01-00000189 / B002-00000164, 30/11/2026).
--  * Ahora: al convertir no se tocan los cilindros que ya estaban en la VSD.
--  * ven_ids_misma_venta (nueva): la VSD y su boleta/factura cuentan como una sola venta para la entrega.
--  * ven_listar_comprobantes / ven_obtener_comprobante: la boleta muestra la orden de salida y el
--    reparto de su VSD (pendiente, en ruta o realizado), y al revés.
--  * doc_crear_desde_venta: rechaza una segunda orden de salida si la otra mitad de la venta ya tiene una.
-- Cambia solo esas líneas sobre la función instalada en cada base (los cuerpos difieren del repo). Si
-- algún texto no aparece exactamente una vez, aborta sin cambiar nada. Idempotente.
-- No corrige cilindros que ya quedaron en PENDIENTE_ENVIO.
BEGIN;

-- Comprobantes que son la misma venta: la VSD/NV y la boleta o factura emitida desde ella.
-- La entrega (orden de salida y reparto) se registra en uno solo de los dos y vale para ambos.
-- Siempre incluye el propio p_id.
DROP FUNCTION IF EXISTS public.ven_ids_misma_venta (p_id integer);

CREATE OR REPLACE FUNCTION public.ven_ids_misma_venta (p_id integer) RETURNS TABLE (id integer) LANGUAGE sql STABLE AS $function$
    SELECT p_id
    UNION
    SELECT CASE WHEN der.id = p_id THEN ori.id ELSE der.id END
    FROM ven_comprobante der
    JOIN ven_comprobante ori ON ori.id = der.id_comprobante_origen AND ori.estado = 1
    JOIN gen_lista_opciones td ON td.id = der.id_tipo_comprobante AND td.descripcion IN ('01', '03')
    JOIN gen_lista_opciones tori ON tori.id = ori.id_tipo_comprobante AND UPPER(tori.descripcion) IN ('NV', 'VSD')
    WHERE der.estado = 1
      AND (der.id = p_id OR der.id_comprobante_origen = p_id);
$function$;

CREATE OR REPLACE FUNCTION pg_temp.parchar_funcion (p_nombre text, p_marca text, p_cambios text[]) RETURNS void LANGUAGE plpgsql AS $fn$
DECLARE
    v_def text;
    v_n integer;
    v_i integer;
    v_ancla text;
BEGIN
    SELECT COUNT(*), MAX(pg_get_functiondef(p.oid)) INTO v_n, v_def
    FROM pg_proc p
    WHERE p.proname = p_nombre AND p.pronamespace = 'public'::regnamespace;

    IF v_n <> 1 THEN
        RAISE EXCEPTION 'Se esperaba una sola función %, hay %', p_nombre, v_n;
    END IF;

    v_def := replace(v_def, E'\r', '');

    IF position(p_marca IN v_def) > 0 THEN
        RETURN;
    END IF;

    FOR v_i IN 1 .. array_length(p_cambios, 1) LOOP
        v_ancla := replace(p_cambios[v_i][1], E'\r', '');
        IF (length(v_def) - length(replace(v_def, v_ancla, ''))) <> length(v_ancla) THEN
            RAISE EXCEPTION '% tiene otro cuerpo: no aparece una sola vez «%»', p_nombre, v_ancla;
        END IF;
        v_def := replace(v_def, v_ancla, replace(p_cambios[v_i][2], E'\r', ''));
    END LOOP;

    EXECUTE v_def;
END;
$fn$;

DO $mig$
BEGIN
    -- ven_crear_comprobante
    PERFORM pg_temp.parchar_funcion('ven_crear_comprobante', $m$od.id_balon = b.id$m$, ARRAY[
        [$a$              AND b.id_estado_balon = v_id_estado_disponible;$a$,
$b$              AND b.id_estado_balon = v_id_estado_disponible
              -- La boleta/factura de una VSD no mueve sus cilindros: ya los reservó, entregó o
              -- recuperó la propia VSD. Si volvieron a almacén siguen DISPONIBLE.
              AND NOT (
                  v_es_conversion_vsd
                  AND EXISTS (
                      SELECT 1
                      FROM ven_comprobante_detalle od
                      WHERE od.id_comprobante = p_id_comprobante_origen
                        AND od.estado = 1
                        AND od.id_balon = b.id
                  )
              );$b$]
    ]);

    -- doc_crear_desde_venta
    PERFORM pg_temp.parchar_funcion('doc_crear_desde_venta', $m$ven_ids_misma_venta$m$, ARRAY[
        [$a$    v_hay_balones_os BOOLEAN;$a$,
$b$    v_hay_balones_os BOOLEAN;
    v_orden_existente TEXT;$b$],
        [$a$    IF v_venta.id_almacen IS NULL THEN$a$,
$b$    -- La VSD y su boleta/factura son una sola venta: si la entrega ya se registró en la otra,
    -- una segunda orden volvería a reservar cilindros ya despachados.
    SELECT format('%s (creada con %s-%s)', d.numero, vc.serie, vc.numero) INTO v_orden_existente
    FROM doc_salida d
    JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
    JOIN ven_comprobante vc ON vc.id = d.id_venta
    WHERE d.id_venta IN (SELECT mv.id FROM ven_ids_misma_venta(p_id_venta) mv)
      AND d.id_venta <> p_id_venta
      AND d.estado = 1
      AND ec.nombre <> 'ANULADA'
    ORDER BY d.id DESC
    LIMIT 1;

    IF v_orden_existente IS NOT NULL THEN
        RETURN json_build_object(
            'error', format('Esta venta ya tiene la orden de salida %s. Ábrela en lugar de generar otra.', v_orden_existente),
            'registro', NULL
        );
    END IF;

    IF v_venta.id_almacen IS NULL THEN$b$]
    ]);

    -- ven_listar_comprobantes
    PERFORM pg_temp.parchar_funcion('ven_listar_comprobantes', $m$ven_ids_misma_venta$m$, ARRAY[
        [$a$a.id_comprobante = c.id$a$,
$b$a.id_comprobante IN (SELECT mv.id FROM ven_ids_misma_venta(c.id) mv)$b$],
        [$a$WHERE ds.id_venta = c.id AND ds.estado = 1$a$,
$b$WHERE ds.id_venta IN (SELECT mv.id FROM ven_ids_misma_venta(c.id) mv) AND ds.estado = 1$b$],
        [$a$WHERE d.id_venta = c.id$a$,
$b$WHERE d.id_venta IN (SELECT mv.id FROM ven_ids_misma_venta(c.id) mv)$b$]
    ]);

    -- ven_obtener_comprobante
    PERFORM pg_temp.parchar_funcion('ven_obtener_comprobante', $m$ven_ids_misma_venta$m$, ARRAY[
        [$a$a.id_comprobante = c.id$a$,
$b$a.id_comprobante IN (SELECT mv.id FROM ven_ids_misma_venta(c.id) mv)$b$],
        [$a$WHERE ds.id_venta = c.id AND ds.estado = 1$a$,
$b$WHERE ds.id_venta IN (SELECT mv.id FROM ven_ids_misma_venta(c.id) mv) AND ds.estado = 1$b$],
        [$a$WHERE d.id_venta = c.id$a$,
$b$WHERE d.id_venta IN (SELECT mv.id FROM ven_ids_misma_venta(c.id) mv)$b$]
    ]);
END;
$mig$;

COMMIT;
