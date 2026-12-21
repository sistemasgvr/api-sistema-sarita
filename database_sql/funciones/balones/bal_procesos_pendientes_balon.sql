-- Procesos operativos que el cilindro aún tiene abiertos y contexto de su estado actual.
-- Se muestra al cambiar el estado a mano en la ficha del cilindro para que el usuario
-- termine el proceso antes de forzar el estado. Cada proceso indica el documento que lo
-- respalda (orden de salida, venta, préstamo, recarga, ruta…).
--   registros: [{ tipo, id_referencia, descripcion, documento, estado_proceso, fecha }]
--   contexto:  { estado, en_poder_de, almacen, ultimo_movimiento: { fecha, tipo, documento } }
DROP FUNCTION IF EXISTS public.bal_procesos_pendientes_balon (p_id_balon integer);

CREATE OR REPLACE FUNCTION public.bal_procesos_pendientes_balon (p_id_balon integer)
RETURNS json LANGUAGE plpgsql STABLE AS $function$
DECLARE
    v_registros JSON;
    v_contexto JSON;
    v_estado TEXT;
BEGIN
    SELECT UPPER(TRIM(eb.nombre)) INTO v_estado
    FROM bal_balon b
    LEFT JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
    WHERE b.id = p_id_balon AND b.estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object(
            'error', 'El balón indicado no existe o está inactivo',
            'registros', '[]'::JSON,
            'total', 0
        );
    END IF;

    WITH actividades AS (
        -- Actividades de agenda (reparto, recojo, …) que incluyen el cilindro y no se cerraron,
        -- con el documento al que pertenecen.
        SELECT DISTINCT ON (a.id)
            a.id,
            a.titulo,
            a.fecha_programada,
            a.id_doc_salida,
            a.id_comprobante,
            ta.nombre AS tipo_actividad,
            ea.nombre AS estado_actividad,
            COALESCE(
                ds.numero,
                vc.serie || '-' || vc.numero,
                pr.numero_prestamo
            ) AS documento
        FROM age_actividad a
        JOIN age_actividad_item i ON i.id_actividad = a.id AND i.estado = 1
        LEFT JOIN gen_lista_opciones ta ON ta.id = a.id_tipo_actividad
        LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
        LEFT JOIN doc_salida ds ON ds.id = a.id_doc_salida
        LEFT JOIN ven_comprobante vc ON vc.id = a.id_comprobante
        LEFT JOIN bal_prestamo pr ON pr.id = a.id_prestamo
        WHERE i.id_balon = p_id_balon
          AND a.estado = 1
          AND UPPER(TRIM(COALESCE(ea.nombre, ''))) NOT IN ('REALIZADA', 'CANCELADA')
        ORDER BY a.id
    ),
    reserva AS (
        -- Cilindro reservado (PENDIENTE_ENVIO / EN_TRANSITO) por una venta u orden de salida.
        -- Se toma el documento más reciente que lo incluye.
        SELECT *
        FROM (
            SELECT
                'VENTA'::text AS origen,
                vc.id AS id_documento,
                vc.serie || '-' || vc.numero AS documento,
                vc.fecha_creacion AS fecha
            FROM ven_comprobante_detalle vd
            JOIN ven_comprobante vc ON vc.id = vd.id_comprobante AND vc.estado = 1
            WHERE vd.id_balon = p_id_balon AND vd.estado = 1

            UNION ALL

            SELECT
                'ORDEN_SALIDA'::text,
                ds.id,
                ds.numero,
                ds.fecha_creacion
            FROM doc_salida_detalle dd
            JOIN doc_salida ds ON ds.id = dd.id_doc_salida AND ds.estado = 1
            JOIN gen_lista_opciones tor ON tor.id = ds.id_tipo_orden
            JOIN gen_lista_opciones ec ON ec.id = ds.id_estado_ciclo
            WHERE dd.id_balon = p_id_balon
              AND dd.estado = 1
              AND tor.nombre <> 'RECARGA_PLANTA_EXTERNA'
              AND ec.nombre <> 'ANULADA'
        ) r
        WHERE v_estado IN ('PENDIENTE_ENVIO', 'EN_TRANSITO')
        ORDER BY r.fecha DESC
        LIMIT 1
    ),
    pendientes AS (
        SELECT
            'ACTIVIDAD'::text AS tipo,
            a.id AS id_referencia,
            COALESCE(INITCAP(LOWER(a.tipo_actividad)), 'Actividad') || ' #' || a.id
                || COALESCE(' — ' || NULLIF(TRIM(a.titulo), ''), '') AS descripcion,
            a.documento::text AS documento,
            a.estado_actividad::text AS estado_proceso,
            a.fecha_programada::timestamp AS fecha
        FROM actividades a

        UNION ALL

        -- Reserva sin actividad de reparto abierta: la entrega no está programada.
        SELECT
            'RESERVA_' || r.origen,
            r.id_documento,
            CASE r.origen
                WHEN 'VENTA' THEN 'Venta ' || r.documento
                ELSE 'Orden de salida ' || r.documento
            END || ' pendiente de entrega — sin actividad de reparto programada',
            r.documento,
            NULL::text,
            r.fecha
        FROM reserva r
        WHERE NOT EXISTS (
            SELECT 1 FROM actividades a
            WHERE (r.origen = 'ORDEN_SALIDA' AND a.id_doc_salida = r.id_documento)
               OR (r.origen = 'VENTA' AND a.id_comprobante = r.id_documento)
               OR UPPER(TRIM(COALESCE(a.tipo_actividad, ''))) = 'REPARTO'
        )

        UNION ALL

        -- Orden de recarga en planta externa generada cuyo retorno del cilindro no se registró.
        SELECT
            'RECARGA_PLANTA'::text,
            d.id,
            'Recarga en planta externa ' || d.numero
                || COALESCE(' — ' || NULLIF(TRIM(pl.razon_social), ''), ''),
            d.numero::text,
            ec.nombre::text,
            d.fecha_creacion
        FROM doc_salida d
        JOIN doc_salida_detalle det
          ON det.id_doc_salida = d.id AND det.estado = 1 AND det.id_balon = p_id_balon
        JOIN gen_lista_opciones tor ON tor.id = d.id_tipo_orden
        JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
        LEFT JOIN cli_clientes pl ON pl.id = d.id_cliente
        WHERE d.estado = 1
          AND tor.nombre = 'RECARGA_PLANTA_EXTERNA'
          AND ec.nombre IN ('GENERADA', 'EMITIDA_SUNAT')
          AND NOT EXISTS (
              SELECT 1
              FROM inv_movimiento m
              JOIN gen_lista_opciones tm ON tm.id = m.id_tipo_movimiento
              LEFT JOIN gen_lista_opciones td ON td.id = m.id_tipo_documento_origen
              WHERE m.estado = 1
                AND m.naturaleza = 'BALON'
                AND m.id_balon = p_id_balon
                AND (
                    -- Retorno registrado desde la orden (finalizar recarga en planta).
                    (UPPER(TRIM(tm.nombre)) = 'ENTRADA_PLANTA_EXTERNA' AND m.id_documento_detalle = det.id)
                    -- Retorno por la actividad de recojo de la orden.
                    OR (
                        UPPER(TRIM(tm.nombre)) = 'ENTRADA_LLENADO'
                        AND UPPER(TRIM(COALESCE(td.nombre, ''))) = 'RECARGA'
                        AND m.id_documento_origen = d.id
                    )
                )
          )

        UNION ALL

        -- Mantenimiento abierto.
        SELECT
            'MANTENIMIENTO'::text,
            mt.id,
            'Mantenimiento #' || mt.id
                || COALESCE(' — ' || NULLIF(TRIM(tm.nombre), ''), ''),
            ('MANT-' || mt.id)::text,
            em.nombre::text,
            mt.fecha_ingreso::timestamp
        FROM bal_mantenimiento mt
        LEFT JOIN gen_lista_opciones em ON em.id = mt.id_estado
        LEFT JOIN gen_lista_opciones tm ON tm.id = mt.id_tipo_mantenimiento
        WHERE mt.id_balon = p_id_balon
          AND mt.estado = 1
          AND UPPER(TRIM(COALESCE(em.nombre, ''))) IN ('PENDIENTE', 'EN_PROCESO')

        UNION ALL

        -- Préstamo con el cilindro aún sin devolver.
        SELECT
            'PRESTAMO'::text,
            pd.id_prestamo,
            'Préstamo ' || COALESCE(p.numero_prestamo, '#' || pd.id_prestamo)
                || COALESCE(' — ' || NULLIF(TRIM(c.razon_social), ''), ''),
            COALESCE(p.numero_prestamo, '#' || pd.id_prestamo)::text,
            ep.nombre::text,
            COALESCE(pd.fecha_prestamo, pd.fecha_entregado)::timestamp
        FROM bal_prestamo_detalle pd
        JOIN bal_prestamo p ON p.id = pd.id_prestamo AND p.estado = 1
        LEFT JOIN cli_clientes c ON c.id = p.id_cliente
        LEFT JOIN gen_lista_opciones ep ON ep.id = pd.id_estado
        WHERE pd.id_balon = p_id_balon
          AND pd.estado = 1
          AND UPPER(TRIM(COALESCE(ep.nombre, ''))) IN ('ACTIVO', 'VENCIDO', 'PENDIENTE')

        UNION ALL

        -- Ruta a pueblos abierta o en ruta con el cilindro.
        SELECT
            'RUTA_PUEBLO'::text,
            r.id,
            'Ruta a pueblos #' || r.id || ' del ' || TO_CHAR(r.fecha, 'DD/MM/YYYY'),
            ('RUTA-' || r.id)::text,
            er.nombre::text,
            r.fecha::timestamp
        FROM bal_ruta_pueblo_detalle rd
        JOIN bal_ruta_pueblo r ON r.id = rd.id_ruta_pueblo AND r.estado = 1
        LEFT JOIN gen_lista_opciones er ON er.id = r.id_estado
        WHERE rd.id_balon = p_id_balon
          AND rd.estado = 1
          AND UPPER(TRIM(COALESCE(er.nombre, ''))) IN ('ABIERTA', 'EN_RUTA')

        UNION ALL

        -- Solicitud de baja sin resolver.
        SELECT
            'SOLICITUD_BAJA'::text,
            bb.id,
            'Solicitud de baja #' || bb.id
                || COALESCE(' — ' || NULLIF(TRIM(mb.nombre), ''), ''),
            ('BAJA-' || bb.id)::text,
            bb.estado_aprobacion::text,
            bb.fecha_creacion
        FROM bal_baja_balon bb
        LEFT JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja
        WHERE bb.id_balon = p_id_balon
          AND bb.estado = 1
          AND bb.estado_aprobacion = 'PENDIENTE'
    )
    SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.fecha DESC NULLS LAST), '[]'::JSON)
    INTO v_registros
    FROM pendientes t;

    -- Contexto del estado actual: dónde/con quién está y qué movimiento lo dejó así.
    SELECT json_build_object(
        'estado', eb.nombre,
        'en_poder_de', cu.razon_social,
        'almacen', al.nombre,
        'ultimo_movimiento', (
            SELECT json_build_object(
                'fecha', m.fecha,
                'tipo', tm.nombre,
                'documento', CASE
                    WHEN UPPER(td.nombre) IN ('ORDEN_SALIDA', 'RECARGA') THEN
                        (SELECT ds.numero FROM doc_salida ds WHERE ds.id = m.id_documento_origen)
                    WHEN UPPER(td.nombre) IN ('FACTURA', 'BOLETA', 'NOTA_VENTA') THEN
                        (SELECT vc.serie || '-' || vc.numero FROM ven_comprobante vc WHERE vc.id = m.id_documento_origen)
                    WHEN UPPER(td.nombre) = 'PRESTAMO' THEN
                        (SELECT pr.numero_prestamo FROM bal_prestamo pr WHERE pr.id = m.id_documento_origen)
                    WHEN td.nombre IS NOT NULL THEN td.nombre || ' #' || m.id_documento_origen
                END
            )
            FROM inv_movimiento m
            JOIN gen_lista_opciones tm ON tm.id = m.id_tipo_movimiento
            LEFT JOIN gen_lista_opciones td ON td.id = m.id_tipo_documento_origen
            WHERE m.id_balon = p_id_balon AND m.estado = 1 AND m.naturaleza = 'BALON'
            ORDER BY m.fecha DESC, m.id DESC
            LIMIT 1
        )
    )
    INTO v_contexto
    FROM bal_balon b
    LEFT JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
    LEFT JOIN cli_clientes cu ON cu.id = b.id_cliente_ubicacion
    LEFT JOIN gen_almacen al ON al.id = b.id_almacen
    WHERE b.id = p_id_balon;

    RETURN json_build_object(
        'registros', v_registros,
        'total', json_array_length(v_registros),
        'contexto', v_contexto
    );
END;
$function$;
