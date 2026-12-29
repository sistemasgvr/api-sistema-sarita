-- Al anular una compra de recarga en planta externa, deshace el ingreso de los cilindros que llegaron con
-- ella: anula su entrada y los devuelve a recarga externa. Se llama con la compra ya anulada y sus
-- cilindros liberados; el gas lo retira después bal_sincronizar_gas_retorno_planta.
-- No toca los que ingresaron desde la guía ni los que ya cubre otra compra activa. Si uno ya tuvo otro
-- movimiento, rechaza la anulación. Devuelve cuántos cilindros volvieron a la planta.
DROP FUNCTION IF EXISTS public.bal_deshacer_ingreso_recarga_compra (p_id_doc_salida integer, p_id_usuario_auditoria integer);

CREATE OR REPLACE FUNCTION public.bal_deshacer_ingreso_recarga_compra (
  p_id_doc_salida integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS integer LANGUAGE plpgsql AS $function$
DECLARE
    v_detalles    INTEGER[];
    v_balones     INTEGER[];
    v_movimientos INTEGER[];
    v_rechazo     TEXT;
BEGIN
    SELECT array_agg(dd.id), array_agg(dd.id_balon), array_agg(m.id)
    INTO v_detalles, v_balones, v_movimientos
    FROM doc_salida_detalle dd
    JOIN com_comprobante_compra ci ON ci.id = dd.id_compra_ingreso AND ci.estado = 0
    LEFT JOIN com_comprobante_compra cc ON cc.id = dd.id_comprobante_compra AND cc.estado = 1
    JOIN inv_movimiento m
      ON m.id_documento_detalle = dd.id
     AND m.id_documento_origen = dd.id_doc_salida
     AND m.id_balon = dd.id_balon
     AND m.naturaleza = 'BALON'
     AND m.estado = 1
    JOIN gen_lista_opciones tm ON tm.id = m.id_tipo_movimiento AND tm.nombre = 'ENTRADA_PLANTA_EXTERNA'
    WHERE dd.id_doc_salida = p_id_doc_salida
      AND dd.estado = 1
      AND cc.id IS NULL;

    IF v_detalles IS NULL THEN
        RETURN 0;
    END IF;

    PERFORM 1 FROM bal_balon WHERE id = ANY (v_balones) ORDER BY id FOR UPDATE;

    SELECT string_agg(
               format('%s (%s)', b.codigo_balon, COALESCE(NULLIF(TRIM(eb.descripcion), ''), eb.nombre, 'sin estado')),
               ', ' ORDER BY b.codigo_balon
           )
    INTO v_rechazo
    FROM bal_balon b
    LEFT JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
    WHERE b.id = ANY (v_balones)
      AND (
          b.estado <> 1
          OR COALESCE(eb.nombre, '') <> 'DISPONIBLE'
          OR EXISTS (
              SELECT 1 FROM inv_movimiento x
              WHERE x.id_balon = b.id
                AND x.naturaleza = 'BALON'
                AND x.estado = 1
                AND x.id > (SELECT MAX(m.id) FROM inv_movimiento m WHERE m.id = ANY (v_movimientos) AND m.id_balon = b.id)
          )
      );

    IF v_rechazo IS NOT NULL THEN
        RAISE EXCEPTION 'No se puede anular: ya tuvo otro movimiento después de ingresar con esta compra el cilindro %', v_rechazo;
    END IF;

    UPDATE inv_movimiento
    SET estado = 0, id_usuario_modificacion = p_id_usuario_auditoria, fecha_modificacion = NOW()
    WHERE id = ANY (v_movimientos);

    -- Igual que los dejó la salida a planta.
    UPDATE bal_balon
    SET id_estado_balon = (
            SELECT lo.id
            FROM gen_lista_opciones lo
            JOIN gen_lista l ON l.id = lo.id_lista
            WHERE l.nombre = 'EstadoBalon' AND lo.nombre = 'EN_RECARGA_EXTERNA' AND lo.estado = 1
            LIMIT 1
        ),
        id_almacen = NULL,
        id_cliente_ubicacion = NULL,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = ANY (v_balones);

    UPDATE doc_salida_detalle
    SET fecha_llegada = NULL,
        id_almacen_llegada = NULL,
        serie_guia_ingreso = NULL,
        numero_guia_ingreso = NULL,
        cantidad_gas_llegada = NULL,
        id_compra_ingreso = NULL,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = ANY (v_detalles);

    -- La cabecera pasa al último ingreso que sigue vigente, o queda sin ingreso.
    UPDATE doc_salida d
    SET fecha_llegada_almacen = u.fecha_llegada,
        fecha_retorno = u.fecha_llegada,
        id_almacen_retorno = u.id_almacen_llegada,
        serie_guia_ingreso = u.serie_guia_ingreso,
        numero_guia_ingreso = u.numero_guia_ingreso
    FROM (SELECT 1) uno
    LEFT JOIN LATERAL (
        SELECT dd.fecha_llegada, dd.id_almacen_llegada, dd.serie_guia_ingreso, dd.numero_guia_ingreso
        FROM bal_cilindros_recarga_planta(p_id_doc_salida) c
        JOIN doc_salida_detalle dd ON dd.id = c.id_detalle
        WHERE c.llego
        ORDER BY dd.fecha_llegada DESC NULLS LAST, dd.id DESC
        LIMIT 1
    ) u ON TRUE
    WHERE d.id = p_id_doc_salida;

    RETURN cardinality(v_detalles);
END;
$function$;
