-- Revierte la custodia de un comprobante: devuelve préstamos, alquileres y anula salidas
DROP FUNCTION IF EXISTS public.ven_cerrar_custodia_comprobante (p_id_comprobante integer, p_id_usuario integer);

CREATE OR REPLACE FUNCTION public.ven_cerrar_custodia_comprobante (
  p_id_comprobante integer,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    v_prestamo RECORD;
    v_detalle RECORD;
    v_recarga RECORD;
    v_alquiler RECORD;
    v_guia RECORD;
    v_mant RECORD;
    v_result JSON;
    v_id_en_almacen INTEGER;
    v_id_estado_final INTEGER;
    v_ref_origen VARCHAR;
    v_id_nc INTEGER;
    v_ref_nc VARCHAR;
    v_glosa VARCHAR(300);
    v_balon RECORD;
    v_balones_no_entregados INTEGER[];
    v_gas RECORD;
    v_baja RECORD;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_id_comprobante IS NULL THEN
        RETURN;
    END IF;

    -- Texto que verá el historial del cilindro: qué documento lo devolvió.
    SELECT c.serie || '-' || c.numero INTO v_ref_origen
    FROM ven_comprobante c WHERE c.id = p_id_comprobante;

    SELECT nc.id, nc.serie || '-' || nc.numero
    INTO v_id_nc, v_ref_nc
    FROM ven_comprobante nc
    INNER JOIN gen_lista_opciones tc ON tc.id = nc.id_tipo_comprobante AND tc.descripcion = '07'
    LEFT JOIN gen_lista_opciones es ON es.id = nc.id_estado_sunat
    WHERE nc.id_comprobante_origen = p_id_comprobante
      AND nc.estado = 1
      AND COALESCE(es.nombre, '') NOT IN ('RECHAZADO', 'BAJA')
    ORDER BY (COALESCE(es.nombre, '') = 'ACEPTADO') DESC, nc.id DESC
    LIMIT 1;

    v_glosa := LEFT(CASE
        WHEN v_id_nc IS NOT NULL THEN
            format('Retorno por nota de crédito %s (anula %s)', v_ref_nc, COALESCE(v_ref_origen, '#' || p_id_comprobante))
        ELSE
            format('Retorno por anulación del comprobante %s', COALESCE(v_ref_origen, '#' || p_id_comprobante))
    END, 300);

    -- La venta deja la baja comercial del cilindro PENDIENTE hasta la entrega.
    -- Si el comprobante se anula antes de entregarse, esa solicitud ya no debe
    -- seguir bloqueando al cilindro para una venta futura: se rechaza.
    FOR v_baja IN
        SELECT bb.id, bb.id_balon, bb.id_motivo_baja, b.id_estado_balon
        FROM bal_baja_balon bb
        INNER JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja
        INNER JOIN gen_lista lm ON lm.id = mb.id_lista
        LEFT JOIN bal_balon b ON b.id = bb.id_balon
        WHERE bb.estado = 1
          AND bb.estado_aprobacion = 'PENDIENTE'
          AND bb.id_comprobante_venta = p_id_comprobante
          AND lm.nombre = 'MotivoBajaBalon'
          AND mb.nombre = 'VENDIDO'
    LOOP
        UPDATE bal_baja_balon
        SET estado_aprobacion = 'RECHAZADA',
            estado = 0,
            observacion = COALESCE(
                NULLIF(TRIM(observacion), ''),
                'Baja comercial anulada con el comprobante'
            ),
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE id = v_baja.id;

        PERFORM bal_registrar_estado_historial(
            v_baja.id_balon,
            'BAJA_RECHAZADA',
            v_baja.id,
            v_baja.id_motivo_baja,
            v_baja.id_estado_balon,
            v_baja.id_estado_balon,
            'Baja comercial anulada con el comprobante',
            p_id_usuario,
            NOW()
        );
    END LOOP;

    -- Cilindros del comprobante que todavía no se entregaron al cliente
    -- (orden de salida pendiente o en camino). Vuelven al almacén con el gas
    -- que se vendió dentro: se usa abajo para reingresar ese gas con la NC.
    SELECT COALESCE(array_agg(DISTINCT b.id), '{}')
    INTO v_balones_no_entregados
    FROM bal_balon b
    INNER JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
    WHERE b.estado = 1
      AND eb.nombre IN ('PENDIENTE_ENVIO', 'EN_TRANSITO')
      AND b.id IN (
          SELECT pd.id_balon
          FROM bal_prestamo pr
          INNER JOIN bal_prestamo_detalle pd ON pd.id_prestamo = pr.id AND pd.estado = 1
          WHERE pr.estado = 1 AND pr.id_comprobante_venta = p_id_comprobante
            AND pd.id_balon IS NOT NULL
          UNION
          SELECT vd.id_balon
          FROM ven_comprobante_detalle vd
          WHERE vd.id_comprobante = p_id_comprobante
            AND vd.estado = 1
            AND vd.id_balon IS NOT NULL
      );

    FOR v_prestamo IN
        SELECT id FROM bal_prestamo
        WHERE estado = 1 AND id_comprobante_venta = p_id_comprobante
    LOOP
        FOR v_detalle IN
            SELECT id FROM bal_prestamo_detalle
            WHERE estado = 1 AND id_prestamo = v_prestamo.id AND fecha_devolucion IS NULL
        LOOP
            v_result := bal_devolver_prestamo_detalle(
                v_detalle.id,
                CURRENT_DATE,
                NULL,
                p_id_usuario,
                'VACIO',
                v_glosa
            );
            PERFORM ven_raise_si_error(v_result);
        END LOOP;
    END LOOP;

    FOR v_recarga IN
        SELECT id, id_balon
        FROM bal_movimiento_recarga
        WHERE estado = 1 AND id_comprobante = p_id_comprobante
    LOOP
        v_result := inv_revertir_por_documento('RECARGA', v_recarga.id, p_id_usuario);
        PERFORM ven_raise_si_error(v_result);

        UPDATE bal_movimiento_recarga
        SET estado = 0, id_usuario_modificacion = p_id_usuario, fecha_modificacion = NOW()
        WHERE id = v_recarga.id AND estado = 1;
    END LOOP;

    FOR v_alquiler IN
        SELECT id FROM bal_alquiler
        WHERE estado = 1 AND id_comprobante_venta = p_id_comprobante
    LOOP
        v_result := bal_devolver_regulador_alquiler(
            v_alquiler.id,
            CURRENT_DATE,
            'BUENO',
            v_glosa,
            p_id_usuario
        );
        IF v_result->>'error' IS NOT NULL
           AND v_result->>'error' NOT ILIKE '%no tiene regulador%'
        THEN
            PERFORM ven_raise_si_error(v_result);
        END IF;

        SELECT lo.id INTO v_id_estado_final
        FROM gen_lista_opciones lo
        INNER JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'EstadoAlquiler' AND lo.nombre = 'FINALIZADO' AND lo.estado = 1
        LIMIT 1;

        UPDATE bal_alquiler
        SET
            fecha_fin_real = COALESCE(fecha_fin_real, CURRENT_DATE),
            id_estado = COALESCE(v_id_estado_final, id_estado),
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE id = v_alquiler.id AND estado = 1;
    END LOOP;

    FOR v_guia IN
        SELECT DISTINCT g.id, c.serie, c.numero
        FROM doc_salida g
        INNER JOIN doc_salida_referencia r ON r.id_doc_salida = g.id AND r.estado = 1
        INNER JOIN ven_comprobante c ON c.id = p_id_comprobante
        INNER JOIN gen_lista_opciones ec ON ec.id = g.id_estado_ciclo
        LEFT JOIN gen_lista_opciones es ON es.id = g.id_estado_sunat
        WHERE g.estado = 1
          AND ec.nombre <> 'ANULADA'
          AND (
              r.id_comprobante = c.id
              OR (
                  UPPER(COALESCE(r.serie, '')) = UPPER(COALESCE(c.serie, ''))
                  AND COALESCE(r.numero, '') = COALESCE(c.numero, '')
              )
          )
          AND COALESCE(UPPER(es.nombre), 'PENDIENTE') <> 'ACEPTADO'
          AND NOT COALESCE(g.emitido_sunat, FALSE)
    LOOP
        v_result := doc_anular_salida(v_guia.id, v_glosa, p_id_usuario);
        PERFORM ven_raise_si_error(v_result);
    END LOOP;

    FOR v_mant IN
        SELECT m.id, m.id_balon, em.nombre AS nombre_estado
        FROM bal_mantenimiento m
        LEFT JOIN gen_lista_opciones em ON em.id = m.id_estado
        WHERE m.estado = 1 AND m.id_comprobante_venta = p_id_comprobante
    LOOP
        IF UPPER(COALESCE(v_mant.nombre_estado, '')) = 'FINALIZADO' THEN
            CONTINUE;
        END IF;

        UPDATE bal_mantenimiento
        SET
            estado = 0,
            id_comprobante_venta = NULL,
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE id = v_mant.id AND estado = 1;

        SELECT lo.id INTO v_id_en_almacen
        FROM gen_lista_opciones lo
        INNER JOIN gen_lista l ON lo.id_lista = l.id
        WHERE l.nombre = 'EstadoBalon' AND lo.nombre = 'DISPONIBLE' AND lo.estado = 1
        LIMIT 1;

        UPDATE bal_balon b
        SET
            id_estado_balon = COALESCE(v_id_en_almacen, b.id_estado_balon),
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE b.id = v_mant.id_balon
          AND b.estado = 1
          AND EXISTS (
              SELECT 1 FROM gen_lista_opciones eb
              WHERE eb.id = b.id_estado_balon
                AND UPPER(COALESCE(eb.nombre, '')) = 'EN_MANTENIMIENTO'
          );
    END LOOP;

    -- Cilindros del comprobante que ya quedaron DISPONIBLES en almacén pero
    -- cuyo último movimiento vigente sigue siendo una salida: pasa cuando el
    -- cilindro estaba PENDIENTE_ENVIO / EN_TRANSITO (la devolución del
    -- préstamo se omite y doc_anular_salida lo libera sin movimiento). Sin
    -- esta entrada el historial muestra "Salida préstamo" como último hecho.
    FOR v_balon IN
        SELECT b.id, b.id_almacen, ult.id_cliente
        FROM bal_balon b
        INNER JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon AND eb.nombre = 'DISPONIBLE'
        CROSS JOIN LATERAL (
            SELECT m.id_tipo_movimiento, m.id_cliente
            FROM inv_movimiento m
            WHERE m.estado = 1 AND m.naturaleza = 'BALON' AND m.id_balon = b.id
            ORDER BY m.fecha DESC, m.id DESC
            LIMIT 1
        ) ult
        WHERE b.estado = 1
          AND b.id_almacen IS NOT NULL
          AND COALESCE(inv_signo_tipo_movimiento(ult.id_tipo_movimiento), 0) < 0
          AND b.id IN (
              SELECT pd.id_balon
              FROM bal_prestamo pr
              INNER JOIN bal_prestamo_detalle pd ON pd.id_prestamo = pr.id AND pd.estado = 1
              WHERE pr.estado = 1 AND pr.id_comprobante_venta = p_id_comprobante
                AND pd.id_balon IS NOT NULL
              UNION
              SELECT vd.id_balon
              FROM ven_comprobante_detalle vd
              WHERE vd.id_comprobante = p_id_comprobante
                AND vd.estado = 1
                AND vd.id_balon IS NOT NULL
          )
    LOOP
        v_result := inv_registrar_movimiento(
            p_naturaleza                   => 'BALON',
            p_codigo_tipo_movimiento       => 'ENTRADA_DEVOLUCION',
            p_fecha                        => LOCALTIMESTAMP,
            p_id_balon                     => v_balon.id,
            p_cantidad                     => 1,
            p_id_almacen_destino           => v_balon.id_almacen,
            p_id_cliente                   => v_balon.id_cliente,
            p_codigo_tipo_documento_origen => CASE WHEN v_id_nc IS NOT NULL THEN 'NOTA_CREDITO' ELSE NULL END,
            p_id_documento_origen          => v_id_nc,
            p_glosa                        => v_glosa,
            p_id_usuario_auditoria         => p_id_usuario,
            p_forzar                       => TRUE
        );
        PERFORM ven_raise_si_error(v_result);
    END LOOP;

    -- Gas vendido dentro de un cilindro que nunca llegó al cliente: la NC lo
    -- salta al crearse (la línea lleva cilindro), así que vuelve aquí al
    -- stock, por la cantidad acreditada en la NC. Si el cilindro ya se había
    -- entregado, el gas se consumió o vuelve vacío y no se reingresa.
    -- Sin NC (baja/eliminación) no aplica: esos flujos revierten la salida
    -- original completa con inv_revertir_por_documento.
    IF v_id_nc IS NOT NULL AND cardinality(v_balones_no_entregados) > 0 THEN
        FOR v_gas IN
            SELECT d.id, d.id_producto, d.cantidad,
                   COALESCE(nc.id_almacen, o.id_almacen) AS id_almacen
            FROM ven_comprobante_detalle d
            INNER JOIN ven_comprobante nc ON nc.id = d.id_comprobante
            INNER JOIN ven_comprobante o ON o.id = p_id_comprobante
            WHERE d.id_comprobante = v_id_nc
              AND d.estado = 1
              AND d.id_balon = ANY (v_balones_no_entregados)
              AND COALESCE(d.cantidad, 0) > 0
              AND ven_producto_mueve_kardex_venta(d.id_producto, d.descripcion)
        LOOP
            v_result := inv_registrar_movimiento(
                p_naturaleza                   => 'PRODUCTO',
                p_codigo_tipo_movimiento       => 'INGRESO',
                p_fecha                        => LOCALTIMESTAMP,
                p_id_producto                  => v_gas.id_producto,
                p_cantidad                     => v_gas.cantidad,
                p_id_almacen_origen            => v_gas.id_almacen,
                p_codigo_tipo_documento_origen => 'NOTA_CREDITO',
                p_id_documento_origen          => v_id_nc,
                p_id_documento_detalle         => v_gas.id,
                p_glosa                        => LEFT(format('Retorno de gas en cilindro no entregado: nota de crédito %s (anula %s)',
                    v_ref_nc, COALESCE(v_ref_origen, '#' || p_id_comprobante)), 300),
                p_id_usuario_auditoria         => p_id_usuario
            );
            PERFORM ven_raise_si_error(v_result);
        END LOOP;
    END IF;

    UPDATE ven_garantia_movimiento gm
    SET estado = 0, id_usuario_modificacion = p_id_usuario, fecha_modificacion = NOW()
    WHERE gm.estado = 1
      AND gm.id_comprobante = p_id_comprobante
      AND NOT EXISTS (
          SELECT 1
          FROM ven_garantia_movimiento d
          INNER JOIN gen_lista_opciones td ON td.id = d.id_tipo_movimiento
          WHERE d.id_garantia = gm.id_garantia
            AND d.estado = 1
            AND UPPER(td.nombre) = 'DEVOLUCION'
      );

    UPDATE ven_garantia g
    SET estado = 0, id_usuario_modificacion = p_id_usuario, fecha_modificacion = NOW()
    WHERE g.estado = 1
      AND COALESCE(g.monto_devuelto, 0) = 0
      AND NOT EXISTS (
          SELECT 1 FROM ven_garantia_movimiento gm
          WHERE gm.id_garantia = g.id AND gm.estado = 1
      )
      AND EXISTS (
          SELECT 1 FROM ven_garantia_movimiento gm0
          WHERE gm0.id_garantia = g.id AND gm0.id_comprobante = p_id_comprobante
      );
END;
$function$;
