-- Corrige qué cilindros de la guía de recarga cubre una compra ya registrada
DROP FUNCTION IF EXISTS public.com_asignar_cilindros_compra (
  p_id_comprobante integer,
  p_balones integer[],
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.com_asignar_cilindros_compra (
  p_id_comprobante integer,
  p_balones integer[],
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_doc_salida INTEGER;
    v_balones INTEGER[];
    v_error TEXT;
    v_linea RECORD;
    v_result JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT id_doc_salida INTO v_id_doc_salida
    FROM com_comprobante_compra
    WHERE id = p_id_comprobante AND estado = 1
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN json_build_object('error', 'La compra no existe o está anulada', 'registro', NULL);
    END IF;

    PERFORM 1 FROM doc_salida WHERE id = v_id_doc_salida AND estado = 1 FOR UPDATE;
    IF NOT FOUND THEN
        RETURN json_build_object('error', 'La compra no está vinculada a una orden de recarga', 'registro', NULL);
    END IF;

    SELECT array_agg(DISTINCT x) INTO v_balones FROM unnest(p_balones) x WHERE x IS NOT NULL;
    v_error := com_validar_cilindros_compra(v_id_doc_salida, v_balones, p_id_comprobante);
    IF v_error IS NOT NULL THEN
        RETURN json_build_object('error', v_error, 'registro', NULL);
    END IF;

    UPDATE doc_salida_detalle
    SET id_comprobante_compra = CASE WHEN id_balon = ANY (v_balones) THEN p_id_comprobante END,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_doc_salida = v_id_doc_salida
      AND estado = 1
      AND id_balon IS NOT NULL
      AND (id_comprobante_compra = p_id_comprobante) IS DISTINCT FROM (id_balon = ANY (v_balones))
      AND (id_comprobante_compra = p_id_comprobante OR id_balon = ANY (v_balones));

    -- Si todos los cilindros de un gas ya habían ingresado, la compra lleva esa cantidad. Con varias
    -- líneas del mismo gas no se sabe cuál corregir: se ajustan a mano.
    FOR v_linea IN
        SELECT MIN(cd.id) AS id, COUNT(cd.id) AS lineas, g.id_producto,
               ROUND(MIN(cd.cantidad) * g.ingresado / NULLIF(g.facturado, 0), 4) AS cantidad
        FROM com_gas_ingresado_compra(p_id_comprobante) g
        LEFT JOIN com_comprobante_compra_detalle cd
          ON cd.id_comprobante = p_id_comprobante AND cd.estado = 1 AND cd.id_producto = g.id_producto
        WHERE g.completo
        GROUP BY g.id_producto, g.ingresado, g.facturado
    LOOP
        IF v_linea.lineas = 0 THEN
            RAISE EXCEPTION '%. Agrega primero la línea de ese gas',
                com_validar_gas_ingresado_compra(p_id_comprobante, v_linea.id_producto);
        ELSIF v_linea.lineas = 1 THEN
            v_result := com_actualizar_compra_detalle(v_linea.id, v_linea.cantidad, NULL, p_id_usuario_auditoria);
            IF v_result->>'error' IS NOT NULL THEN
                RAISE EXCEPTION '%', v_result->>'error';
            END IF;
        END IF;
    END LOOP;

    PERFORM bal_sincronizar_gas_retorno_planta(v_id_doc_salida, p_id_usuario_auditoria);

    RETURN com_obtener_compra(p_id_comprobante);
END;
$function$;
