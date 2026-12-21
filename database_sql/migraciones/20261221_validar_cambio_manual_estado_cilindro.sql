-- Validación del cambio manual de estado del cilindro (incidencia compra E001-4387 /
-- orden OS-01-2026-000124: cilindros pasados a DISPONIBLE a mano con el recojo pendiente).
--  * bal_procesos_pendientes_balon: lista lo que el cilindro aún tiene abierto, con el documento
--    que lo respalda (reparto/recojo, reserva de venta u orden de salida sin reparto, ruta a pueblos,
--    recarga en planta sin retorno, mantenimiento, préstamo sin devolver, baja por aprobar).
--  * bal_actualizar_balon: nuevos parámetros p_motivo_cambio_estado y p_cambio_manual. Con
--    p_cambio_manual = TRUE (ficha del cilindro), si cambia el estado exige comentario
--    (mín. 10 caracteres) y, si pasa a PRESTADO_CLIENTE / EN_PODER_CLIENTE, el cliente.
--    Registra el cambio en bal_balon_estado_historial (CAMBIO_MANUAL) con los procesos que
--    seguían pendientes. Al pasarlo a mano a DISPONIBLE se limpia el cliente en cuyo poder estaba
--    (no el propietario). Los procesos automáticos no envían p_cambio_manual: sin cambios.
--  * bal_balon_estado_historial admite el tipo de evento CAMBIO_MANUAL.
-- Idempotente. Reversión: docs/reversion-20261221-cambio-manual-estado-cilindro-produccion.sql
BEGIN;

ALTER TABLE public.bal_balon_estado_historial
    DROP CONSTRAINT IF EXISTS chk_bal_estado_historial_tipo;

ALTER TABLE public.bal_balon_estado_historial
    ADD CONSTRAINT chk_bal_estado_historial_tipo CHECK (
        (tipo_evento)::text = ANY (ARRAY[
            'SOLICITUD_BAJA', 'BAJA_APROBADA', 'BAJA_RECHAZADA', 'REACTIVACION', 'CAMBIO_MANUAL'
        ]::text[])
    );

COMMENT ON TABLE public.bal_balon_estado_historial IS 'Timeline de bajas, reactivaciones y cambios manuales de estado del cilindro (trazabilidad).';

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


-- Registra un evento de baja, reactivación o cambio manual en el historial de estados del balón
DROP FUNCTION IF EXISTS public.bal_registrar_estado_historial (
  p_id_balon integer,
  p_tipo_evento text,
  p_id_baja integer,
  p_id_motivo_baja integer,
  p_id_estado_anterior integer,
  p_id_estado_nuevo integer,
  p_observacion text,
  p_id_usuario integer,
  p_fecha_evento timestamp with time zone
);

CREATE OR REPLACE FUNCTION public.bal_registrar_estado_historial (
  p_id_balon integer,
  p_tipo_evento text,
  p_id_baja integer DEFAULT NULL::integer,
  p_id_motivo_baja integer DEFAULT NULL::integer,
  p_id_estado_anterior integer DEFAULT NULL::integer,
  p_id_estado_nuevo integer DEFAULT NULL::integer,
  p_observacion text DEFAULT NULL::text,
  p_id_usuario integer DEFAULT NULL::integer,
  p_fecha_evento timestamp with time zone DEFAULT NULL::timestamp with time zone
) RETURNS integer LANGUAGE plpgsql AS $function$
DECLARE
    v_id INTEGER;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_id_balon IS NULL THEN
        RETURN NULL;
    END IF;

    IF p_tipo_evento IS NULL OR p_tipo_evento NOT IN (
        'SOLICITUD_BAJA', 'BAJA_APROBADA', 'BAJA_RECHAZADA', 'REACTIVACION', 'CAMBIO_MANUAL'
    ) THEN
        RETURN NULL;
    END IF;

    INSERT INTO bal_balon_estado_historial (
        id_balon, tipo_evento, id_baja, id_motivo_baja,
        id_estado_anterior, id_estado_nuevo, observacion,
        id_usuario, fecha_evento,
        id_usuario_creacion, id_usuario_modificacion
    )
    VALUES (
        p_id_balon, p_tipo_evento, p_id_baja, p_id_motivo_baja,
        p_id_estado_anterior, p_id_estado_nuevo, NULLIF(TRIM(p_observacion), ''),
        p_id_usuario, COALESCE(p_fecha_evento, NOW()),
        p_id_usuario, p_id_usuario
    )
    RETURNING id INTO v_id;

    RETURN v_id;
END;
$function$;


-- Lista paginada del historial de estados de un balón
DROP FUNCTION IF EXISTS public.bal_listar_estado_historial (
  p_id_balon integer,
  p_limite integer,
  p_offset integer
);

CREATE OR REPLACE FUNCTION public.bal_listar_estado_historial (
  p_id_balon integer,
  p_limite integer DEFAULT 50,
  p_offset integer DEFAULT 0
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_registros JSON;
    v_total BIGINT;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF NOT EXISTS (SELECT 1 FROM bal_balon WHERE id = p_id_balon AND estado = 1) THEN
        RETURN json_build_object('error', 'El balón indicado no existe o está inactivo', 'registros', '[]'::JSON, 'total', 0);
    END IF;

    SELECT COUNT(*) INTO v_total
    FROM bal_balon_estado_historial h
    WHERE h.id_balon = p_id_balon AND h.estado = 1;

    SELECT COALESCE(json_agg(row_to_json(t)), '[]'::JSON) INTO v_registros
    FROM (
        SELECT
            h.id,
            h.id_balon,
            h.tipo_evento,
            CASE h.tipo_evento
                WHEN 'SOLICITUD_BAJA' THEN 'Solicitud de baja'
                WHEN 'BAJA_APROBADA' THEN 'Baja aprobada'
                WHEN 'BAJA_RECHAZADA' THEN 'Baja rechazada'
                WHEN 'REACTIVACION' THEN 'Reactivación'
                WHEN 'CAMBIO_MANUAL' THEN 'Cambio manual de estado'
                ELSE h.tipo_evento
            END AS nombre_tipo_evento,
            h.id_baja,
            h.id_motivo_baja,
            mb.nombre AS nombre_motivo_baja,
            h.id_estado_anterior,
            ea.nombre AS nombre_estado_anterior,
            h.id_estado_nuevo,
            en.nombre AS nombre_estado_nuevo,
            h.observacion,
            h.id_usuario,
            u.nombre AS nombre_usuario,
            h.fecha_evento,
            h.fecha_creacion
        FROM bal_balon_estado_historial h
        LEFT JOIN gen_lista_opciones mb ON h.id_motivo_baja = mb.id
        LEFT JOIN gen_lista_opciones ea ON h.id_estado_anterior = ea.id
        LEFT JOIN gen_lista_opciones en ON h.id_estado_nuevo = en.id
        LEFT JOIN auth_usuarios u ON h.id_usuario = u.id
        WHERE h.id_balon = p_id_balon AND h.estado = 1
        ORDER BY h.fecha_evento DESC, h.id DESC
        LIMIT p_limite
        OFFSET p_offset
    ) t;

    RETURN json_build_object('registros', v_registros, 'total', v_total);
END;
$function$;


-- Actualiza balon. Con p_cambio_manual (ficha del cilindro) un cambio de estado exige
-- comentario, cliente si pasa a PRESTADO_CLIENTE / EN_PODER_CLIENTE, y queda en el historial.
DROP FUNCTION IF EXISTS public.bal_actualizar_balon (
  p_id integer,
  p_codigo_balon character varying,
  p_libro_cilindro character varying,
  p_pagina_libro integer,
  p_fecha_registro date,
  p_id_almacen integer,
  p_id_cliente_ubicacion integer,
  p_id_propietario integer,
  p_id_cliente_propietario integer,
  p_id_referencia integer,
  p_id_tipo_balon integer,
  p_id_producto_gas integer,
  p_id_estado_balon integer,
  p_fecha_ultima_prueba_hidrostatica date,
  p_vigencia_prueba_hidrostatica_anios integer,
  p_fecha_proxima_prueba_hidrostatica date,
  p_fecha_fabricacion date,
  p_numero_recepcion character varying,
  p_presion_actual numeric,
  p_observacion character varying,
  p_numero_serie character varying,
  p_id_marca_cilindro integer,
  p_id_organo_inspector integer,
  p_organo_inspector_no_aplica boolean,
  p_anio_fabricacion smallint,
  p_mes_fabricacion smallint,
  p_id_planta integer,
  p_tipo_valvula character varying,
  p_peso_aproximado_kg numeric,
  p_sello_inspeccion character varying,
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.bal_actualizar_balon (
  p_id integer,
  p_codigo_balon character varying DEFAULT NULL::character varying,
  p_libro_cilindro character varying DEFAULT NULL::character varying,
  p_pagina_libro integer DEFAULT NULL::integer,
  p_fecha_registro date DEFAULT NULL::date,
  p_id_almacen integer DEFAULT NULL::integer,
  p_id_cliente_ubicacion integer DEFAULT NULL::integer,
  p_id_propietario integer DEFAULT NULL::integer,
  p_id_cliente_propietario integer DEFAULT NULL::integer,
  p_id_referencia integer DEFAULT NULL::integer,
  p_id_tipo_balon integer DEFAULT NULL::integer,
  p_id_producto_gas integer DEFAULT NULL::integer,
  p_id_estado_balon integer DEFAULT NULL::integer,
  p_fecha_ultima_prueba_hidrostatica date DEFAULT NULL::date,
  p_vigencia_prueba_hidrostatica_anios integer DEFAULT NULL::integer,
  p_fecha_proxima_prueba_hidrostatica date DEFAULT NULL::date,
  p_fecha_fabricacion date DEFAULT NULL::date,
  p_numero_recepcion character varying DEFAULT NULL::character varying,
  p_presion_actual numeric DEFAULT NULL::numeric,
  p_observacion character varying DEFAULT NULL::character varying,
  p_numero_serie character varying DEFAULT NULL::character varying,
  p_id_marca_cilindro integer DEFAULT NULL::integer,
  p_id_organo_inspector integer DEFAULT NULL::integer,
  p_organo_inspector_no_aplica boolean DEFAULT NULL::boolean,
  p_anio_fabricacion smallint DEFAULT NULL::smallint,
  p_mes_fabricacion smallint DEFAULT NULL::smallint,
  p_id_planta integer DEFAULT NULL::integer,
  p_tipo_valvula character varying DEFAULT NULL::character varying,
  p_peso_aproximado_kg numeric DEFAULT NULL::numeric,
  p_sello_inspeccion character varying DEFAULT NULL::character varying,
  p_id_usuario_auditoria integer DEFAULT NULL::integer,
  p_motivo_cambio_estado character varying DEFAULT NULL::character varying,
  p_cambio_manual boolean DEFAULT false
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_codigo VARCHAR;
    v_numero_serie VARCHAR;
    v_anio_fabricacion SMALLINT;
    v_mes_fabricacion SMALLINT;
    v_fecha_fabricacion DATE;
    v_fecha_ultima_ph DATE;
    v_vigencia_ph INTEGER;
    v_fecha_proxima_ph DATE;
    v_id_tipo_balon INTEGER;
    v_tiene_historial_ph BOOLEAN;
    v_id_propietario INTEGER;
    v_prop_nombre VARCHAR;
    v_id_planta INTEGER;
    v_id_cliente_propietario INTEGER;
    v_prop_nombre_anterior VARCHAR;
    v_liberar_ubicacion BOOLEAN := FALSE;
    v_id_estado_anterior INTEGER;
    v_estado_nuevo_nombre VARCHAR;
    v_cambia_estado BOOLEAN := FALSE;
    v_motivo VARCHAR;
    v_pendientes JSON;
    v_resumen_pendientes TEXT;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_mes_fabricacion IS NOT NULL AND (p_mes_fabricacion < 1 OR p_mes_fabricacion > 12) THEN
        RETURN json_build_object('error', 'El mes de fabricación debe estar entre 1 y 12', 'registro', NULL);
    END IF;

    IF p_id_planta IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM cli_clientes WHERE id = p_id_planta AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'La planta / proveedor indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    v_codigo := NULLIF(TRIM(p_codigo_balon), '');

    IF v_codigo IS NOT NULL AND EXISTS (
        SELECT 1 FROM bal_balon
        WHERE LOWER(TRIM(codigo_balon)) = LOWER(v_codigo) AND id <> p_id
    ) THEN
        RETURN json_build_object('error', 'Ya existe otro balón con el código ' || v_codigo, 'registro', NULL);
    END IF;

    SELECT
        COALESCE(p_anio_fabricacion, anio_fabricacion),
        COALESCE(p_mes_fabricacion, mes_fabricacion),
        COALESCE(p_fecha_fabricacion, fecha_fabricacion),
        COALESCE(p_fecha_ultima_prueba_hidrostatica, fecha_ultima_prueba_hidrostatica),
        COALESCE(p_vigencia_prueba_hidrostatica_anios, vigencia_prueba_hidrostatica_anios, 5),
        COALESCE(p_id_tipo_balon, id_tipo_balon),
        EXISTS (
            SELECT 1 FROM bal_balon_ph_historial h
            WHERE h.id_balon = bal_balon.id AND h.estado = 1
              AND COALESCE(h.observacion, '') NOT ILIKE 'PH calculado desde fabricación%'
        )
    INTO
        v_anio_fabricacion,
        v_mes_fabricacion,
        v_fecha_fabricacion,
        v_fecha_ultima_ph,
        v_vigencia_ph,
        v_id_tipo_balon,
        v_tiene_historial_ph
    FROM bal_balon
    WHERE id = p_id AND estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('registro', NULL);
    END IF;

    -- Cambio manual de estado (ficha del cilindro). Los procesos automáticos
    -- (recojo, recarga, préstamo…) llaman con p_cambio_manual = FALSE y no se validan aquí.
    SELECT id_estado_balon INTO v_id_estado_anterior
    FROM bal_balon WHERE id = p_id AND estado = 1;

    v_cambia_estado := p_id_estado_balon IS NOT NULL
        AND p_id_estado_balon IS DISTINCT FROM v_id_estado_anterior;

    IF p_cambio_manual AND v_cambia_estado THEN
        SELECT UPPER(TRIM(glo.nombre)) INTO v_estado_nuevo_nombre
        FROM gen_lista_opciones glo
        WHERE glo.id = p_id_estado_balon AND glo.estado = 1;

        IF v_estado_nuevo_nombre IS NULL THEN
            RETURN json_build_object('error', 'El estado indicado no existe o está inactivo', 'registro', NULL);
        END IF;

        v_motivo := NULLIF(TRIM(p_motivo_cambio_estado), '');
        IF v_motivo IS NULL OR LENGTH(v_motivo) < 10 THEN
            RETURN json_build_object(
                'error', 'El cambio manual de estado requiere un comentario que justifique el motivo (mínimo 10 caracteres)',
                'registro', NULL
            );
        END IF;

        IF v_estado_nuevo_nombre IN ('PRESTADO_CLIENTE', 'EN_PODER_CLIENTE') THEN
            IF p_id_cliente_ubicacion IS NULL THEN
                RETURN json_build_object(
                    'error', 'Para pasar el cilindro a En préstamo o En poder de cliente debes seleccionar el cliente',
                    'registro', NULL
                );
            END IF;
            IF NOT EXISTS (
                SELECT 1 FROM cli_clientes WHERE id = p_id_cliente_ubicacion AND estado = 1
            ) THEN
                RETURN json_build_object('error', 'El cliente indicado no existe o está inactivo', 'registro', NULL);
            END IF;
        END IF;

        -- Se deja constancia de los procesos que seguían abiertos al forzar el estado.
        v_pendientes := bal_procesos_pendientes_balon(p_id) -> 'registros';
        SELECT string_agg(
                   (x ->> 'descripcion') || COALESCE(' (' || (x ->> 'estado_proceso') || ')', ''),
                   '; '
               )
        INTO v_resumen_pendientes
        FROM json_array_elements(COALESCE(v_pendientes, '[]'::JSON)) x;
    END IF;

    SELECT COALESCE(p_id_propietario, b.id_propietario)
    INTO v_id_propietario
    FROM bal_balon b
    WHERE b.id = p_id AND b.estado = 1;

    SELECT UPPER(glo.nombre) INTO v_prop_nombre
    FROM gen_lista_opciones glo
    WHERE glo.id = v_id_propietario;

    SELECT UPPER(glo.nombre) INTO v_prop_nombre_anterior
    FROM bal_balon b
    LEFT JOIN gen_lista_opciones glo ON glo.id = b.id_propietario
    WHERE b.id = p_id AND b.estado = 1;

    -- Liberación del propietario (ficha del cilindro): el envase era de un cliente,
    -- pasa a otro propietario y queda en un almacén nuestro. Ese cliente ya no lo
    -- tiene, así que también se borra la ubicación en cliente. Solo cuando el
    -- propietario se envía explícitamente (los procesos automáticos no lo envían).
    IF p_id_propietario IS NOT NULL
       AND COALESCE(v_prop_nombre_anterior, '') IN ('CLIENTE', 'GARANTIA_CLIENTE')
       AND COALESCE(v_prop_nombre, '') NOT IN ('CLIENTE', 'GARANTIA_CLIENTE')
       AND COALESCE(p_id_almacen, (SELECT id_almacen FROM bal_balon WHERE id = p_id)) IS NOT NULL
    THEN
        v_liberar_ubicacion := TRUE;
    END IF;

    IF v_prop_nombre = 'PLANTA' THEN
        SELECT COALESCE(p_id_planta, b.id_planta)
        INTO v_id_planta
        FROM bal_balon b
        WHERE b.id = p_id AND b.estado = 1;

        IF p_id_propietario IS NOT NULL AND p_id_planta IS NULL THEN
            SELECT CASE
                WHEN UPPER(COALESCE(prop.nombre, '')) = 'PLANTA' THEN b.id_planta
                ELSE NULL
            END
            INTO v_id_planta
            FROM bal_balon b
            LEFT JOIN gen_lista_opciones prop ON prop.id = b.id_propietario
            WHERE b.id = p_id AND b.estado = 1;
        END IF;

        IF v_id_planta IS NULL THEN
            RETURN json_build_object(
                'error', 'Si el propietario es planta, debe indicar el proveedor concreto (ej. Swiss Gas)',
                'registro', NULL
            );
        END IF;
        v_id_cliente_propietario := NULL;
    ELSIF v_prop_nombre IN ('CLIENTE', 'GARANTIA_CLIENTE') THEN
        SELECT COALESCE(p_id_cliente_propietario, b.id_cliente_propietario)
        INTO v_id_cliente_propietario
        FROM bal_balon b
        WHERE b.id = p_id AND b.estado = 1;

        IF p_id_propietario IS NOT NULL AND p_id_cliente_propietario IS NULL THEN
            SELECT CASE
                WHEN UPPER(COALESCE(prop.nombre, '')) IN ('CLIENTE', 'GARANTIA_CLIENTE')
                THEN b.id_cliente_propietario
                ELSE NULL
            END
            INTO v_id_cliente_propietario
            FROM bal_balon b
            LEFT JOIN gen_lista_opciones prop ON prop.id = b.id_propietario
            WHERE b.id = p_id AND b.estado = 1;
        END IF;

        IF v_id_cliente_propietario IS NULL THEN
            RETURN json_build_object(
                'error', 'Si el propietario es cliente, debe indicar el cliente propietario',
                'registro', NULL
            );
        END IF;
        v_id_planta := NULL;
    ELSE
        v_id_planta := NULL;
        v_id_cliente_propietario := NULL;
    END IF;

    IF v_id_tipo_balon IS NULL THEN
        RETURN json_build_object('error', 'El tipo de balón es obligatorio', 'registro', NULL);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM bal_tipo_balon WHERE id = v_id_tipo_balon AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'El tipo de balón indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    IF COALESCE(p_id_producto_gas, (
        SELECT id_producto_gas FROM bal_balon WHERE id = p_id
    )) IS NULL THEN
        RETURN json_build_object('error', 'El gas (producto) es obligatorio', 'registro', NULL);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pro_producto
        WHERE id = COALESCE(p_id_producto_gas, (
            SELECT id_producto_gas FROM bal_balon WHERE id = p_id
        ))
          AND estado = 1
          AND es_gas = TRUE
    ) THEN
        RETURN json_build_object(
            'error',
            'El gas indicado no existe, está inactivo o no es un producto de gas',
            'registro',
            NULL
        );
    END IF;

    IF v_anio_fabricacion IS NOT NULL AND v_mes_fabricacion IS NOT NULL THEN
        v_fecha_fabricacion := make_date(v_anio_fabricacion::INT, v_mes_fabricacion::INT, 1);
    ELSIF v_fecha_fabricacion IS NOT NULL THEN
        v_fecha_fabricacion := make_date(
            EXTRACT(YEAR FROM v_fecha_fabricacion)::INT,
            EXTRACT(MONTH FROM v_fecha_fabricacion)::INT,
            1
        );
        v_anio_fabricacion := COALESCE(v_anio_fabricacion, EXTRACT(YEAR FROM v_fecha_fabricacion)::SMALLINT);
        v_mes_fabricacion := COALESCE(v_mes_fabricacion, EXTRACT(MONTH FROM v_fecha_fabricacion)::SMALLINT);
    END IF;

    IF v_id_tipo_balon IS NOT NULL THEN
        SELECT COALESCE(p_vigencia_prueba_hidrostatica_anios, tb.vigencia_ph_anios, v_vigencia_ph, 5)
        INTO v_vigencia_ph
        FROM bal_tipo_balon tb
        WHERE tb.id = v_id_tipo_balon;
    END IF;

    IF p_fecha_ultima_prueba_hidrostatica IS NOT NULL THEN
        v_fecha_ultima_ph := make_date(
            EXTRACT(YEAR FROM p_fecha_ultima_prueba_hidrostatica)::INT,
            EXTRACT(MONTH FROM p_fecha_ultima_prueba_hidrostatica)::INT,
            1
        );
    ELSIF NOT v_tiene_historial_ph AND v_fecha_fabricacion IS NOT NULL THEN
        v_fecha_ultima_ph := v_fecha_fabricacion;
    ELSIF v_fecha_ultima_ph IS NOT NULL THEN
        v_fecha_ultima_ph := make_date(
            EXTRACT(YEAR FROM v_fecha_ultima_ph)::INT,
            EXTRACT(MONTH FROM v_fecha_ultima_ph)::INT,
            1
        );
    END IF;

    v_fecha_proxima_ph := COALESCE(
        CASE
            WHEN p_fecha_proxima_prueba_hidrostatica IS NOT NULL
            THEN make_date(
                EXTRACT(YEAR FROM p_fecha_proxima_prueba_hidrostatica)::INT,
                EXTRACT(MONTH FROM p_fecha_proxima_prueba_hidrostatica)::INT,
                1
            )
        END,
        CASE
            WHEN v_fecha_ultima_ph IS NOT NULL
            THEN (v_fecha_ultima_ph + make_interval(years => v_vigencia_ph))::DATE
        END
    );

    v_numero_serie := COALESCE(NULLIF(TRIM(p_numero_serie), ''), v_codigo);

    UPDATE bal_balon
    SET
        codigo_balon = COALESCE(v_codigo, codigo_balon),
        numero_serie = COALESCE(v_numero_serie, numero_serie),
        libro_cilindro = COALESCE(p_libro_cilindro, libro_cilindro),
        pagina_libro = COALESCE(p_pagina_libro, pagina_libro),
        fecha_registro = COALESCE(p_fecha_registro, fecha_registro),
        id_almacen = COALESCE(p_id_almacen, id_almacen),
        id_cliente_ubicacion = CASE
            WHEN v_liberar_ubicacion THEN NULL
            -- Pasarlo a mano a DISPONIBLE = llegó a nuestro almacén: ya no está en poder de
            -- ningún cliente. El propietario (empresa, cliente o planta) no cambia.
            WHEN p_cambio_manual AND v_cambia_estado AND v_estado_nuevo_nombre = 'DISPONIBLE' THEN NULL
            ELSE COALESCE(p_id_cliente_ubicacion, id_cliente_ubicacion)
        END,
        id_propietario = COALESCE(p_id_propietario, id_propietario),
        id_cliente_propietario = v_id_cliente_propietario,
        id_referencia = COALESCE(p_id_referencia, id_referencia),
        id_marca_cilindro = COALESCE(p_id_marca_cilindro, id_marca_cilindro),
        id_organo_inspector = COALESCE(p_id_organo_inspector, id_organo_inspector),
        organo_inspector_no_aplica = COALESCE(p_organo_inspector_no_aplica, organo_inspector_no_aplica),
        id_tipo_balon = COALESCE(p_id_tipo_balon, id_tipo_balon),
        id_producto_gas = COALESCE(p_id_producto_gas, id_producto_gas),
        id_estado_balon = COALESCE(p_id_estado_balon, id_estado_balon),
        id_planta = v_id_planta,
        fecha_ultima_prueba_hidrostatica = COALESCE(v_fecha_ultima_ph, fecha_ultima_prueba_hidrostatica),
        vigencia_prueba_hidrostatica_anios = COALESCE(v_vigencia_ph, vigencia_prueba_hidrostatica_anios),
        fecha_proxima_prueba_hidrostatica = COALESCE(v_fecha_proxima_ph, fecha_proxima_prueba_hidrostatica),
        fecha_fabricacion = COALESCE(v_fecha_fabricacion, fecha_fabricacion),
        anio_fabricacion = COALESCE(v_anio_fabricacion, anio_fabricacion),
        mes_fabricacion = COALESCE(v_mes_fabricacion, mes_fabricacion),
        numero_recepcion = COALESCE(p_numero_recepcion, numero_recepcion),
        presion_actual = COALESCE(p_presion_actual, presion_actual),
        observacion = COALESCE(p_observacion, observacion),
        tipo_valvula = CASE
            WHEN p_tipo_valvula IS NULL THEN tipo_valvula
            ELSE NULLIF(TRIM(p_tipo_valvula), '')
        END,
        peso_aproximado_kg = COALESCE(p_peso_aproximado_kg, peso_aproximado_kg),
        sello_inspeccion = CASE
            WHEN p_sello_inspeccion IS NULL THEN sello_inspeccion
            ELSE NULLIF(TRIM(p_sello_inspeccion), '')
        END,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id AND estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('registro', NULL);
    END IF;

    IF p_cambio_manual AND v_cambia_estado THEN
        PERFORM bal_registrar_estado_historial(
            p_id_balon           => p_id,
            p_tipo_evento        => 'CAMBIO_MANUAL',
            p_id_estado_anterior => v_id_estado_anterior,
            p_id_estado_nuevo    => p_id_estado_balon,
            p_observacion        => LEFT(
                v_motivo || COALESCE(' | Procesos pendientes al cambiar: ' || v_resumen_pendientes, ''),
                500
            ),
            p_id_usuario         => p_id_usuario_auditoria
        );
    END IF;

    RETURN bal_obtener_balon(p_id);
END;
$function$;


COMMIT;
