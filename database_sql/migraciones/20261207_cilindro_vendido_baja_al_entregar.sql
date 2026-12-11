-- Baja comercial del cilindro vendido: se aprueba recién al entregar.
--  1) Funciones: la venta deja la baja VENDIDO PENDIENTE; mostrador y reparto la
--     aprueban al entregar; la anulación de la venta la rechaza. Las bajas
--     comerciales dejan de listarse como pendientes de aprobación manual.
--  2) Reparación de datos: cilindros vendidos que quedaron DADO_DE_BAJA al emitir
--     la venta y aún no registran entrega (reparto vigente o solo orden de
--     salida, sin actividad REALIZADA) vuelven a PENDIENTE_ENVIO con su baja
--     PENDIENTE para que la cierre la entrega. Si el reparto ya está REALIZADA,
--     la venta se considera entregada y no se toca.
-- Idempotente: DROP/CREATE OR REPLACE y la reparación solo toca casos vigentes.
BEGIN;

-- 1) Funciones: baja comercial aprobada al entregar.

-- ---------------------------------------------------------------------------
-- funciones/balones/bal_aprobar_baja_balon.sql
-- ---------------------------------------------------------------------------
-- Aprueba una solicitud de baja de balón y cambia su estado
DROP FUNCTION IF EXISTS public.bal_aprobar_baja_balon (
  p_id_baja integer,
  p_id_usuario_autoriza integer,
  p_id_usuario_auditoria integer
);

DROP FUNCTION IF EXISTS public.bal_aprobar_baja_balon (
  p_id_baja integer,
  p_id_usuario_autoriza integer,
  p_id_usuario_auditoria integer,
  p_omitir_permiso boolean
);

CREATE OR REPLACE FUNCTION public.bal_aprobar_baja_balon (
  p_id_baja integer,
  p_id_usuario_autoriza integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer,
  p_omitir_permiso boolean DEFAULT FALSE
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_balon INTEGER;
    v_id_motivo_baja INTEGER;
    v_motivo_detalle VARCHAR;
    v_id_cliente_comprador INTEGER;
    v_id_comprobante_venta INTEGER;
    v_observacion VARCHAR;
    v_fecha_baja DATE;
    v_id_movimiento INTEGER;
    v_id_estado_baja INTEGER;
    v_id_estado_anterior INTEGER;
    v_nombre_motivo VARCHAR;
    v_nombre_estado_destino VARCHAR;
    v_id_almacen INTEGER;
    v_id_usuario INTEGER;
    v_codigo_tipo_comp VARCHAR;
    v_codigo_tipo_doc_ref VARCHAR;
    v_mov JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    -- En las aprobaciones internas (entrega de la venta) el autorizador puede
    -- faltar en datos antiguos; la venta ya fue autorizada al emitirse.
    IF p_id_usuario_autoriza IS NULL AND NOT COALESCE(p_omitir_permiso, FALSE) THEN
        RETURN json_build_object('error', 'Debe indicar el administrador autorizador', 'registro', NULL);
    END IF;

    SELECT
        bb.id_balon,
        bb.id_motivo_baja,
        bb.motivo_detalle,
        bb.id_cliente_comprador,
        bb.id_comprobante_venta,
        bb.observacion,
        bb.fecha_baja
    INTO
        v_id_balon,
        v_id_motivo_baja,
        v_motivo_detalle,
        v_id_cliente_comprador,
        v_id_comprobante_venta,
        v_observacion,
        v_fecha_baja
    FROM bal_baja_balon bb
    WHERE bb.id = p_id_baja
      AND bb.estado = 1
      AND bb.estado_aprobacion = 'PENDIENTE';

    IF v_id_balon IS NULL THEN
        RETURN json_build_object('error', 'La solicitud de baja no existe o ya fue procesada', 'registro', NULL);
    END IF;

    SELECT id_estado_balon, id_almacen
    INTO v_id_estado_anterior, v_id_almacen
    FROM bal_balon
    WHERE id = v_id_balon AND estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('error', 'El balón indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    -- Cuando la baja se aprueba al entregar (mostrador o reparto), el cilindro ya
    -- salió del almacén y id_almacen es NULL. La salida de kardex de la venta se
    -- registra contra el almacén del comprobante que lo vendió.
    IF v_id_almacen IS NULL AND v_id_comprobante_venta IS NOT NULL THEN
        SELECT c.id_almacen INTO v_id_almacen
        FROM ven_comprobante c
        WHERE c.id = v_id_comprobante_venta AND c.estado = 1;
    END IF;

    SELECT lo.nombre
    INTO v_nombre_motivo
    FROM gen_lista_opciones lo
    INNER JOIN gen_lista l ON lo.id_lista = l.id
    WHERE lo.id = v_id_motivo_baja
      AND l.nombre = 'MotivoBajaBalon'
      AND lo.estado = 1;

    -- Las bajas comerciales generadas por una venta se aprueban al entregar
    -- (mostrador o reparto) con p_omitir_permiso. Aprobarlas a mano antes de la
    -- entrega dejaría el cilindro DADO_DE_BAJA y bloquearía el reparto.
    IF NOT COALESCE(p_omitir_permiso, FALSE)
       AND v_nombre_motivo = 'VENDIDO'
       AND v_id_comprobante_venta IS NOT NULL
    THEN
        RETURN json_build_object(
            'error',
            'La baja por venta de cilindro se aprueba automáticamente al confirmar la entrega (mostrador o reparto). No requiere aprobación manual.',
            'registro',
            NULL
        );
    END IF;

    -- Autorización:
    --  * Operativa: administrador con 'bajas_balon.aprobar' (cualquier motivo).
    --  * Comercial: baja por VENTA ligada a un comprobante, con 'comprobantes.vender_envase'
    --    (permiso comercial, sin exigir rol Administrador).
    --  * Entrega: los flujos internos (confirmar mostrador / culminar reparto) aprueban
    --    la baja comercial con p_omitir_permiso = TRUE, porque la venta ya fue autorizada
    --    al emitirse y el usuario que entrega no necesariamente tiene permisos de baja.
    IF NOT COALESCE(p_omitir_permiso, FALSE)
       AND NOT auth_usuario_es_admin_con_permiso(p_id_usuario_autoriza, 'bajas_balon.aprobar')
       AND NOT (
           v_nombre_motivo = 'VENDIDO'
           AND v_id_comprobante_venta IS NOT NULL
           AND EXISTS (
               SELECT 1
               FROM auth_usuarios u
               INNER JOIN auth_usuarios_roles ur ON ur.id_usuario = u.id AND ur.estado = TRUE
               INNER JOIN auth_roles r ON r.id = ur.id_rol AND r.estado = TRUE
               INNER JOIN auth_roles_permisos rp ON rp.id_rol = r.id AND rp.estado = TRUE
               INNER JOIN auth_permisos p ON p.id = rp.id_permiso AND p.estado = TRUE
               WHERE u.id = p_id_usuario_autoriza
                 AND u.estado = TRUE
                 AND p.nombre IN ('comprobantes.vender_envase', 'auth.todo')
           )
       )
    THEN
        RETURN json_build_object(
            'error',
            CASE
                WHEN v_nombre_motivo = 'VENDIDO' AND v_id_comprobante_venta IS NOT NULL
                    THEN 'No tienes permiso para vender el envase (cilindro). Solicita el permiso comercial "Vender envase".'
                ELSE 'La baja debe ser autorizada por un administrador con permiso de aprobar bajas de cilindro'
            END,
            'registro',
            NULL
        );
    END IF;

    v_nombre_estado_destino := CASE
        WHEN v_nombre_motivo = 'ROBO' THEN 'ROBO'
        ELSE 'DADO_DE_BAJA'
    END;

    SELECT lo.id INTO v_id_estado_baja
    FROM gen_lista_opciones lo
    INNER JOIN gen_lista l ON lo.id_lista = l.id
    WHERE l.nombre = 'EstadoBalon' AND lo.nombre = v_nombre_estado_destino AND lo.estado = 1;

    IF v_id_estado_baja IS NULL THEN
        RETURN json_build_object(
            'error',
            format('No está configurado el estado %s', v_nombre_estado_destino),
            'registro', NULL
        );
    END IF;

    v_id_usuario := COALESCE(p_id_usuario_auditoria, p_id_usuario_autoriza);

    IF v_nombre_motivo = 'VENDIDO' THEN
        v_codigo_tipo_doc_ref := NULL;
        IF v_id_comprobante_venta IS NOT NULL THEN
            SELECT lo.descripcion INTO v_codigo_tipo_comp
            FROM ven_comprobante c
            INNER JOIN gen_lista_opciones lo ON lo.id = c.id_tipo_comprobante
            WHERE c.id = v_id_comprobante_venta AND c.estado = 1;

            v_codigo_tipo_doc_ref := CASE
                WHEN v_codigo_tipo_comp = '01' THEN 'FACTURA'
                WHEN v_codigo_tipo_comp = '03' THEN 'BOLETA'
                WHEN v_codigo_tipo_comp IN ('NV', 'VSD') THEN 'NOTA_VENTA'
                ELSE 'FACTURA'
            END;
        END IF;

        v_mov := bal_registrar_salida_documento(
            v_id_balon,
            'SALIDA_VENTA',
            v_id_comprobante_venta,
            v_codigo_tipo_doc_ref,
            v_id_cliente_comprador,
            v_id_almacen,
            NULL,
            FALSE,
            NULL,
            COALESCE(v_observacion, 'Baja por venta de cilindro'),
            v_id_usuario
        );

        IF v_mov->>'error' IS NOT NULL THEN
            RETURN json_build_object('error', v_mov->>'error', 'registro', NULL);
        END IF;

        v_id_movimiento := (v_mov->'registro'->>'id')::INTEGER;
    END IF;

    UPDATE bal_baja_balon
    SET
        estado_aprobacion = 'APROBADA',
        id_usuario_autoriza = p_id_usuario_autoriza,
        fecha_autorizacion = NOW(),
        id_movimiento = v_id_movimiento,
        id_usuario_modificacion = v_id_usuario,
        fecha_modificacion = NOW()
    WHERE id = p_id_baja;

    UPDATE bal_balon
    SET
        id_estado_balon = v_id_estado_baja,
        id_almacen = NULL,
        id_cliente_ubicacion = CASE WHEN v_nombre_motivo = 'VENDIDO' THEN v_id_cliente_comprador ELSE id_cliente_ubicacion END,
        presion_actual = NULL,
        id_usuario_modificacion = v_id_usuario,
        fecha_modificacion = NOW()
    WHERE id = v_id_balon AND estado = 1;

    PERFORM bal_registrar_estado_historial(
        v_id_balon,
        'BAJA_APROBADA',
        p_id_baja,
        v_id_motivo_baja,
        v_id_estado_anterior,
        v_id_estado_baja,
        COALESCE(NULLIF(TRIM(v_observacion), ''), NULLIF(TRIM(v_motivo_detalle), ''), 'Baja aprobada'),
        v_id_usuario,
        NOW()
    );

    RETURN bal_obtener_baja_balon(p_id_baja);
END;
$function$;

-- ---------------------------------------------------------------------------
-- funciones/balones/bal_rechazar_baja_balon.sql
-- ---------------------------------------------------------------------------
-- Rechaza una solicitud de baja de balón
DROP FUNCTION IF EXISTS public.bal_rechazar_baja_balon (
  p_id_baja integer,
  p_id_usuario_autoriza integer,
  p_motivo_rechazo character varying,
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.bal_rechazar_baja_balon (
  p_id_baja integer,
  p_id_usuario_autoriza integer,
  p_motivo_rechazo character varying DEFAULT NULL::character varying,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_balon INTEGER;
    v_id_motivo_baja INTEGER;
    v_id_estado_actual INTEGER;
    v_observacion VARCHAR;
    v_id_usuario INTEGER;
    v_id_comprobante_venta INTEGER;
    v_nombre_motivo VARCHAR;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_id_usuario_autoriza IS NULL THEN
        RETURN json_build_object('error', 'Debe indicar el administrador que rechaza', 'registro', NULL);
    END IF;

    IF NOT auth_usuario_es_admin_con_permiso(p_id_usuario_autoriza, 'bajas_balon.rechazar')
       AND NOT auth_usuario_es_admin_con_permiso(p_id_usuario_autoriza, 'bajas_balon.aprobar')
    THEN
        RETURN json_build_object(
            'error',
            'Solo un administrador con permiso de rechazar/aprobar bajas de cilindro puede rechazar la solicitud',
            'registro',
            NULL
        );
    END IF;

    SELECT bb.id_balon, bb.id_motivo_baja, bb.id_comprobante_venta, b.id_estado_balon
    INTO v_id_balon, v_id_motivo_baja, v_id_comprobante_venta, v_id_estado_actual
    FROM bal_baja_balon bb
    INNER JOIN bal_balon b ON b.id = bb.id_balon
    WHERE bb.id = p_id_baja
      AND bb.estado = 1
      AND bb.estado_aprobacion = 'PENDIENTE';

    IF v_id_balon IS NULL THEN
        RETURN json_build_object('error', 'La solicitud de baja no existe o ya fue procesada', 'registro', NULL);
    END IF;

    -- La baja comercial de una venta la cierra el flujo de entrega o la
    -- anulación del comprobante; rechazarla aquí dejaría la venta sin baja.
    IF v_id_comprobante_venta IS NOT NULL THEN
        SELECT lo.nombre
        INTO v_nombre_motivo
        FROM gen_lista_opciones lo
        INNER JOIN gen_lista l ON lo.id_lista = l.id
        WHERE lo.id = v_id_motivo_baja
          AND l.nombre = 'MotivoBajaBalon'
          AND lo.estado = 1;

        IF v_nombre_motivo = 'VENDIDO' THEN
            RETURN json_build_object(
                'error',
                'La baja por venta de cilindro la gestiona la entrega de la venta o la anulación del comprobante.',
                'registro',
                NULL
            );
        END IF;
    END IF;

    v_id_usuario := COALESCE(p_id_usuario_auditoria, p_id_usuario_autoriza);
    v_observacion := CASE
        WHEN p_motivo_rechazo IS NOT NULL AND TRIM(p_motivo_rechazo) <> ''
            THEN TRIM(p_motivo_rechazo)
        ELSE NULL
    END;

    UPDATE bal_baja_balon
    SET
        estado_aprobacion = 'RECHAZADA',
        estado = 0,
        id_usuario_autoriza = p_id_usuario_autoriza,
        fecha_autorizacion = NOW(),
        observacion = COALESCE(v_observacion, observacion),
        id_usuario_modificacion = v_id_usuario,
        fecha_modificacion = NOW()
    WHERE id = p_id_baja;

    PERFORM bal_registrar_estado_historial(
        v_id_balon,
        'BAJA_RECHAZADA',
        p_id_baja,
        v_id_motivo_baja,
        v_id_estado_actual,
        v_id_estado_actual,
        COALESCE(v_observacion, 'Solicitud de baja rechazada'),
        v_id_usuario,
        NOW()
    );

    RETURN bal_obtener_baja_balon(p_id_baja);
END;
$function$;

-- ---------------------------------------------------------------------------
-- funciones/balones/bal_listar_solicitudes_baja.sql
-- ---------------------------------------------------------------------------
-- Lista solicitudes baja con filtros y paginación
DROP FUNCTION IF EXISTS public.bal_listar_solicitudes_baja (
  p_busqueda character varying,
  p_limite integer,
  p_offset integer,
  p_estado_aprobacion character varying
);

CREATE OR REPLACE FUNCTION public.bal_listar_solicitudes_baja (
  p_busqueda character varying DEFAULT ''::character varying,
  p_limite integer DEFAULT 10,
  p_offset integer DEFAULT 0,
  p_estado_aprobacion character varying DEFAULT NULL::character varying
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_registros JSON;
    v_total BIGINT;
    v_estado VARCHAR := NULLIF(UPPER(TRIM(COALESCE(p_estado_aprobacion, ''))), '');
BEGIN
    SET TIME ZONE 'America/Lima';

    IF v_estado = 'TODOS' THEN
        v_estado := NULL;
    END IF;

    SELECT COUNT(*) INTO v_total
    FROM bal_baja_balon bb
    INNER JOIN bal_balon b ON bb.id_balon = b.id
    LEFT JOIN gen_lista_opciones mb ON bb.id_motivo_baja = mb.id
    LEFT JOIN auth_usuarios us ON bb.id_usuario_solicita = us.id
    WHERE bb.estado = 1
      AND (v_estado IS NULL OR bb.estado_aprobacion = v_estado)
      -- Las bajas comerciales de una venta POS nacen PENDIENTES y las aprueba el
      -- flujo de entrega (mostrador/reparto); no se gestionan desde esta bandeja.
      AND NOT (
          bb.estado_aprobacion = 'PENDIENTE'
          AND bb.id_comprobante_venta IS NOT NULL
          AND EXISTS (
              SELECT 1
              FROM gen_lista_opciones mbo
              INNER JOIN gen_lista lmo ON lmo.id = mbo.id_lista
              WHERE mbo.id = bb.id_motivo_baja
                AND lmo.nombre = 'MotivoBajaBalon'
                AND mbo.nombre = 'VENDIDO'
          )
      )
      AND (
          p_busqueda = ''
          OR gen_texto_coincide(b.codigo_balon, p_busqueda)
          OR gen_texto_coincide(COALESCE(b.numero_serie, ''), p_busqueda)
          OR gen_texto_coincide(COALESCE(mb.nombre, ''), p_busqueda)
          OR gen_texto_coincide(COALESCE(us.nombre, ''), p_busqueda)
      );

    SELECT COALESCE(json_agg(row_to_json(t)), '[]'::JSON) INTO v_registros
    FROM (
        SELECT
            bb.id,
            bb.id_balon,
            b.codigo_balon,
            b.numero_serie,
            bb.id_motivo_baja,
            mb.nombre AS nombre_motivo_baja,
            bb.fecha_baja,
            bb.motivo_detalle,
            bb.id_cliente_comprador,
            cc.razon_social AS nombre_cliente_comprador,
            bb.serie_comprobante,
            bb.numero_comprobante,
            bb.monto_venta,
            bb.observacion,
            bb.id_usuario_solicita,
            us.nombre AS nombre_usuario_solicita,
            bb.estado_aprobacion,
            bb.fecha_creacion
        FROM bal_baja_balon bb
        INNER JOIN bal_balon b ON bb.id_balon = b.id
        LEFT JOIN gen_lista_opciones mb ON bb.id_motivo_baja = mb.id
        LEFT JOIN cli_clientes cc ON bb.id_cliente_comprador = cc.id
        LEFT JOIN auth_usuarios us ON bb.id_usuario_solicita = us.id
        WHERE bb.estado = 1
          AND (v_estado IS NULL OR bb.estado_aprobacion = v_estado)
          -- Las bajas comerciales de una venta POS nacen PENDIENTES y las aprueba el
          -- flujo de entrega (mostrador/reparto); no se gestionan desde esta bandeja.
          AND NOT (
              bb.estado_aprobacion = 'PENDIENTE'
              AND bb.id_comprobante_venta IS NOT NULL
              AND EXISTS (
                  SELECT 1
                  FROM gen_lista_opciones mbo
                  INNER JOIN gen_lista lmo ON lmo.id = mbo.id_lista
                  WHERE mbo.id = bb.id_motivo_baja
                    AND lmo.nombre = 'MotivoBajaBalon'
                    AND mbo.nombre = 'VENDIDO'
              )
          )
          AND (
              p_busqueda = ''
              OR gen_texto_coincide(b.codigo_balon, p_busqueda)
              OR gen_texto_coincide(COALESCE(b.numero_serie, ''), p_busqueda)
              OR gen_texto_coincide(COALESCE(mb.nombre, ''), p_busqueda)
              OR gen_texto_coincide(COALESCE(us.nombre, ''), p_busqueda)
          )
        ORDER BY
            CASE WHEN bb.estado_aprobacion = 'PENDIENTE' THEN 0 ELSE 1 END ASC,
            bb.fecha_creacion DESC,
            bb.id DESC
        LIMIT p_limite
        OFFSET p_offset
    ) t;

    RETURN json_build_object('registros', v_registros, 'total', v_total);
END;
$function$;

-- ---------------------------------------------------------------------------
-- funciones/ventas/ven_aplicar_efectos_pos.sql
-- ---------------------------------------------------------------------------
-- Aplica los efectos de una venta POS: préstamos, alquileres, bajas, recargas y garantías.
-- Las bajas por venta de cilindro quedan PENDIENTES: se aprueban recién cuando la
-- venta se entrega (mostrador o culminación del reparto), no al emitir el comprobante.
DROP FUNCTION IF EXISTS public.ven_aplicar_efectos_pos (
  p_id_comprobante integer,
  p_efectos json,
  p_id_usuario integer
);

CREATE OR REPLACE FUNCTION public.ven_aplicar_efectos_pos (
  p_id_comprobante integer,
  p_efectos json,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    v_id_cliente INTEGER;
    v_serie VARCHAR;
    v_numero VARCHAR;
    v_item JSON;
    v_arr JSON;
    v_result JSON;
    v_id_prestamo INTEGER;
    v_id_alquiler INTEGER;
    v_garantia JSON;
    v_periodo JSON;
    v_id_producto INTEGER;
    v_id_prestamo_detalle INTEGER;
    v_garantia_balon JSON;
    v_id_balon_garantia INTEGER;
    v_id_propietario_garantia INTEGER;
    v_vigencia_ph_garantia INTEGER;
    v_fecha_ultima_ph_garantia DATE;
    v_fecha_proxima_ph_garantia DATE;
    v_observacion_balon_garantia VARCHAR;
    v_mov_garantia JSON;
    v_id_estado_balon_almacen INTEGER;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_id_comprobante IS NULL OR p_efectos IS NULL OR p_efectos::TEXT IN ('null', '{}', '[]') THEN
        RETURN;
    END IF;

    SELECT id_cliente, serie, numero
    INTO v_id_cliente, v_serie, v_numero
    FROM ven_comprobante
    WHERE id = p_id_comprobante AND estado = 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'El comprobante no existe o está inactivo';
    END IF;

    v_arr := CASE WHEN json_typeof(p_efectos->'recargas') = 'array' THEN p_efectos->'recargas' ELSE '[]'::JSON END;
    FOR v_item IN SELECT value FROM json_array_elements(v_arr)
    LOOP
        v_result := bal_vincular_recarga_cliente_comprobante(
            p_id_comprobante,
            v_id_cliente,
            NULLIF(v_item->>'idBalon', '')::INTEGER,
            NULLIF(v_item->>'idProducto', '')::INTEGER,
            NULLIF(v_item->>'capacidad', '')::NUMERIC,
            NULLIF(v_item->>'idAlmacen', '')::INTEGER,
            NULLIF(TRIM(COALESCE(v_item->>'observacion', '')), ''),
            NULLIF(v_item->>'idBalonOrigen', '')::INTEGER,
            p_id_usuario
        );
        PERFORM ven_raise_si_error(v_result);
    END LOOP;

    v_arr := CASE WHEN json_typeof(p_efectos->'prestamos') = 'array' THEN p_efectos->'prestamos' ELSE '[]'::JSON END;
    FOR v_item IN SELECT value FROM json_array_elements(v_arr)
    LOOP
        IF NULLIF(v_item->>'idPrestamoRenovar', '') IS NOT NULL THEN
            v_result := bal_renovar_prestamo(
                p_id_prestamo                => (v_item->>'idPrestamoRenovar')::INTEGER,
                p_id_balon_nuevo             => NULLIF(v_item->>'idBalon', '')::INTEGER,
                p_id_usuario                 => p_id_usuario,
                p_id_comprobante_venta_nuevo => p_id_comprobante,
                p_mantener_garantia          => COALESCE((v_item->>'mantenerGarantiaPrestamo')::BOOLEAN, TRUE),
                p_fecha_retorno_pactada      => NULLIF(v_item->>'fechaRetornoPactada', '')::DATE
            );
            PERFORM ven_raise_si_error(v_result);
            v_id_prestamo := (v_result->'registro'->>'id')::INTEGER;
            IF v_id_prestamo IS NULL THEN
                RAISE EXCEPTION 'No se pudo renovar el préstamo';
            END IF;

            SELECT pd.id INTO v_id_prestamo_detalle
            FROM bal_prestamo_detalle pd
            WHERE pd.id_prestamo = v_id_prestamo
              AND pd.rol = 'ENTREGADO'
              AND pd.estado = 1
            ORDER BY pd.id DESC
            LIMIT 1;
        ELSE
            v_result := bal_crear_prestamo(
                NULLIF(v_item->>'idTipoPrestamo', '')::INTEGER,
                NULL,
                v_id_cliente,
                NULL,
                NULLIF(v_item->>'idAlmacen', '')::INTEGER,
                NULLIF(v_item->>'fechaSalida', '')::DATE,
                NULLIF(v_item->>'fechaRetornoPactada', '')::DATE,
                NULL,
                NULLIF(TRIM(COALESCE(v_item->>'titulo', '')), ''),
                NULLIF(TRIM(COALESCE(v_item->>'observacion', '')), ''),
                NULLIF(v_item->>'idEstado', '')::INTEGER,
                p_id_comprobante,
                NULL,
                p_id_usuario
            );
            PERFORM ven_raise_si_error(v_result);
            v_id_prestamo := (v_result->'registro'->>'id')::INTEGER;
            IF v_id_prestamo IS NULL THEN
                RAISE EXCEPTION 'No se pudo crear el préstamo POS';
            END IF;

            v_result := bal_crear_prestamo_detalle(
                v_id_prestamo,
                NULLIF(v_item->>'idBalon', '')::INTEGER,
                NULLIF(v_item->>'idProducto', '')::INTEGER,
                NULL,
                NULLIF(COALESCE(v_item->>'fechaEntregado', v_item->>'fechaSalida'), '')::DATE,
                NULLIF(COALESCE(v_item->>'fechaPrestamo', v_item->>'fechaSalida'), '')::DATE,
                30,
                NULLIF(COALESCE(v_item->>'fechaVencimiento', v_item->>'fechaRetornoPactada'), '')::DATE,
                NULL, NULL, NULL, NULL, NULL,
                NULLIF(v_item->>'idEstadoDetalle', '')::INTEGER,
                NULLIF(TRIM(COALESCE(v_item->>'observacionDetalle', '')), ''),
                p_id_usuario
            );
            PERFORM ven_raise_si_error(v_result);
            v_id_prestamo_detalle := (v_result->'registro'->>'id')::INTEGER;
        END IF;

        IF v_id_prestamo_detalle IS NOT NULL
           AND NULLIF(v_item->>'idBalon', '') IS NOT NULL
           AND NULLIF(v_item->>'fechaRetornoPactada', '') IS NOT NULL
        THEN
            v_result := age_crear_recojo_origen(
                'PRESTAMO',
                v_id_prestamo,
                NULLIF(v_item->>'fechaRetornoPactada', '')::DATE,
                TIME '08:00',
                NULL::INTEGER,
                'Recojo automático generado al vender el préstamo',
                p_id_usuario
            );
            PERFORM ven_raise_si_error(v_result);
        END IF;

        v_garantia := v_item->'garantia';
        IF json_typeof(v_garantia) = 'object'
           AND COALESCE(NULLIF(v_garantia->>'monto', '')::NUMERIC, 0) > 0
        THEN
            v_result := ven_crear_garantia(
                v_id_cliente,
                (v_garantia->>'monto')::NUMERIC,
                p_id_comprobante,
                v_id_prestamo,
                NULLIF(v_garantia->>'idProducto', '')::INTEGER,
                NULL,
                COALESCE(NULLIF(v_garantia->>'cantidadVenta', '')::NUMERIC, 1),
                NULLIF(v_garantia->>'idUnidadMedida', '')::INTEGER,
                NULLIF(v_garantia->>'fechaRegistro', '')::DATE,
                NULLIF(TRIM(COALESCE(v_garantia->>'observacion', '')), ''),
                p_id_usuario,
                NULL,
                NULLIF(v_garantia->>'idMedioPago', '')::INTEGER,
                NULLIF(v_garantia->>'idCuentaBancaria', '')::INTEGER,
                NULLIF(TRIM(COALESCE(v_garantia->>'numeroOperacion', '')), ''),
                v_id_prestamo_detalle
            );
            PERFORM ven_raise_si_error(v_result);
        END IF;

        v_garantia_balon := v_item->'garantiaBalon';
        IF json_typeof(v_garantia_balon) = 'object'
           AND NULLIF(v_garantia_balon->>'codigoBalon', '') IS NOT NULL
        THEN
            v_vigencia_ph_garantia := COALESCE(
                NULLIF(v_garantia_balon->>'vigenciaPruebaHidrostaticaAnios', '')::INTEGER, 5
            );
            v_fecha_ultima_ph_garantia := NULLIF(v_garantia_balon->>'fechaUltimaPruebaHidrostatica', '')::DATE;
            v_fecha_proxima_ph_garantia := CASE
                WHEN v_fecha_ultima_ph_garantia IS NOT NULL
                THEN (v_fecha_ultima_ph_garantia + (v_vigencia_ph_garantia || ' years')::INTERVAL)::DATE
                ELSE NULL
            END;

            v_observacion_balon_garantia := NULLIF(TRIM(COALESCE(v_garantia_balon->>'observacion', '')), '');
            IF v_fecha_proxima_ph_garantia IS NOT NULL AND v_fecha_proxima_ph_garantia < CURRENT_DATE THEN
                v_observacion_balon_garantia := TRIM(
                    COALESCE(v_observacion_balon_garantia || ' — ', '')
                    || 'Prueba hidrostática vencida al recibir en garantía ('
                    || TO_CHAR(v_fecha_proxima_ph_garantia, 'DD/MM/YYYY') || ')'
                );
            END IF;

            SELECT lo.id INTO v_id_propietario_garantia
            FROM gen_lista_opciones lo
            INNER JOIN gen_lista l ON lo.id_lista = l.id
            WHERE l.nombre = 'PropietarioBalon' AND lo.nombre = 'CLIENTE' AND lo.estado = 1
            LIMIT 1;

            IF v_id_propietario_garantia IS NULL THEN
                RAISE EXCEPTION 'Falta la opción CLIENTE en el catálogo PropietarioBalon';
            END IF;

            SELECT lo.id INTO v_id_estado_balon_almacen
            FROM gen_lista_opciones lo
            INNER JOIN gen_lista l ON lo.id_lista = l.id
            WHERE l.nombre = 'EstadoBalon' AND lo.nombre = 'DISPONIBLE' AND lo.estado = 1
            LIMIT 1;

            v_result := bal_crear_balon(
                p_codigo_balon                          => TRIM(v_garantia_balon->>'codigoBalon'),
                p_fecha_registro                        => CURRENT_DATE,
                p_id_almacen                             => NULLIF(v_item->>'idAlmacen', '')::INTEGER,
                p_id_propietario                        => v_id_propietario_garantia,
                p_id_cliente_propietario                => v_id_cliente,
                p_id_tipo_balon                         => NULLIF(v_garantia_balon->>'idTipoBalon', '')::INTEGER,
                p_id_producto_gas                       => NULLIF(v_garantia_balon->>'idProductoGas', '')::INTEGER,
                p_id_estado_balon                       => v_id_estado_balon_almacen,
                p_fecha_ultima_prueba_hidrostatica      => v_fecha_ultima_ph_garantia,
                p_vigencia_prueba_hidrostatica_anios    => v_vigencia_ph_garantia,
                p_fecha_proxima_prueba_hidrostatica     => v_fecha_proxima_ph_garantia,
                p_observacion                            => v_observacion_balon_garantia,
                p_numero_serie                          => NULLIF(v_garantia_balon->>'numeroSerie', ''),
                p_id_usuario_auditoria                  => p_id_usuario
            );
            PERFORM ven_raise_si_error(v_result);
            v_id_balon_garantia := (v_result->'registro'->>'id')::INTEGER;

            IF v_id_balon_garantia IS NULL THEN
                RAISE EXCEPTION 'No se pudo registrar el cilindro de garantía';
            END IF;

            v_mov_garantia := inv_registrar_movimiento(
                p_naturaleza                    => 'BALON',
                p_codigo_tipo_movimiento        => 'ENTRADA_GARANTIA',
                p_id_balon                      => v_id_balon_garantia,
                p_cantidad                      => 1,
                p_id_almacen_destino            => NULLIF(v_item->>'idAlmacen', '')::INTEGER,
                p_id_cliente                    => v_id_cliente,
                p_codigo_tipo_documento_origen  => 'PRESTAMO',
                p_id_documento_origen           => v_id_prestamo,
                p_glosa                         => 'Cilindro dejado en garantía por el cliente',
                p_id_usuario_auditoria          => p_id_usuario
            );
            PERFORM ven_raise_si_error(v_mov_garantia);

            v_result := bal_crear_prestamo_detalle(
                p_id_prestamo            => v_id_prestamo,
                p_id_balon               => v_id_balon_garantia,
                p_id_producto            => NULLIF(v_garantia_balon->>'idProductoGas', '')::INTEGER,
                p_observacion            => 'Cilindro recibido en garantía',
                p_id_usuario_auditoria   => p_id_usuario,
                p_rol                    => 'GARANTIA'
            );
            PERFORM ven_raise_si_error(v_result);
        END IF;
    END LOOP;

    IF COALESCE(
        NULLIF(p_efectos->>'generarGre', '')::BOOLEAN,
        NULLIF(p_efectos->>'generar_gre', '')::BOOLEAN,
        FALSE
    ) THEN
        PERFORM ven_pos_crear_guia_remision(p_id_comprobante, p_id_usuario);
    END IF;

    v_arr := CASE WHEN json_typeof(p_efectos->'alquileres') = 'array' THEN p_efectos->'alquileres' ELSE '[]'::JSON END;
    FOR v_item IN SELECT value FROM json_array_elements(v_arr)
    LOOP
        v_result := bal_crear_alquiler(
            NULL,
            v_id_cliente,
            NULLIF(v_item->>'idAlmacen', '')::INTEGER,
            NULLIF(v_item->>'fechaInicio', '')::DATE,
            NULLIF(v_item->>'fechaFinPactada', '')::DATE,
            NULL,
            COALESCE(NULLIF(v_item->>'tarifaDiaria', '')::NUMERIC, 0),
            COALESCE(NULLIF(v_item->>'totalCobrado', '')::NUMERIC, 0),
            NULL,
            NULLIF(TRIM(COALESCE(v_item->>'observacion', '')), ''),
            p_id_comprobante,
            NULLIF(v_item->>'idProductoRegulador', '')::INTEGER,
            NULLIF(v_item->>'idProductoStock', '')::INTEGER,
            p_id_usuario
        );
        PERFORM ven_raise_si_error(v_result);
        v_id_alquiler := (v_result->'registro'->>'id')::INTEGER;
        IF v_id_alquiler IS NULL THEN
            RAISE EXCEPTION 'No se pudo crear el alquiler POS';
        END IF;

        v_periodo := v_item->'periodo';
        IF json_typeof(v_periodo) = 'object' THEN
            v_result := bal_registrar_alquiler_periodo(
                v_id_alquiler,
                NULLIF(v_periodo->>'fechaInicio', '')::DATE,
                NULLIF(v_periodo->>'fechaFin', '')::DATE,
                COALESCE(NULLIF(v_periodo->>'monto', '')::NUMERIC, 0),
                NULLIF(v_periodo->>'idProducto', '')::INTEGER,
                p_id_comprobante,
                NULLIF(TRIM(COALESCE(v_periodo->>'observacion', '')), ''),
                p_id_usuario
            );
            PERFORM ven_raise_si_error(v_result);
        END IF;

        v_garantia := v_item->'garantia';
        IF json_typeof(v_garantia) = 'object'
           AND COALESCE(NULLIF(v_garantia->>'monto', '')::NUMERIC, 0) > 0
        THEN
            v_id_producto := COALESCE(
                NULLIF(v_garantia->>'idProducto', '')::INTEGER,
                NULLIF(v_item->>'idProductoRegulador', '')::INTEGER
            );
            v_result := ven_crear_garantia(
                v_id_cliente,
                (v_garantia->>'monto')::NUMERIC,
                p_id_comprobante,
                NULL,
                v_id_producto,
                NULL,
                COALESCE(NULLIF(v_garantia->>'cantidadVenta', '')::NUMERIC, 1),
                NULLIF(v_garantia->>'idUnidadMedida', '')::INTEGER,
                NULLIF(v_garantia->>'fechaRegistro', '')::DATE,
                NULLIF(TRIM(COALESCE(v_garantia->>'observacion', '')), ''),
                p_id_usuario,
                v_id_alquiler,
                NULLIF(v_garantia->>'idMedioPago', '')::INTEGER,
                NULLIF(v_garantia->>'idCuentaBancaria', '')::INTEGER,
                NULLIF(TRIM(COALESCE(v_garantia->>'numeroOperacion', '')), '')
            );
            PERFORM ven_raise_si_error(v_result);
        END IF;
    END LOOP;

    v_arr := CASE WHEN json_typeof(p_efectos->'mantenimientos') = 'array' THEN p_efectos->'mantenimientos' ELSE '[]'::JSON END;
    FOR v_item IN SELECT value FROM json_array_elements(v_arr)
    LOOP
        v_result := bal_crear_mantenimiento(
            NULLIF(v_item->>'idBalon', '')::INTEGER,
            NULLIF(v_item->>'fechaIngreso', '')::DATE,
            NULLIF(v_item->>'idTipoMantenimiento', '')::INTEGER,
            NULL,
            NULLIF(TRIM(COALESCE(v_item->>'descripcion', '')), ''),
            COALESCE(NULLIF(v_item->>'costo', '')::NUMERIC, 0),
            FALSE,
            NULL,
            NULL,
            p_id_comprobante,
            NULL,
            NULLIF(TRIM(COALESCE(v_item->>'observacion', '')), ''),
            p_id_usuario,
            NULL,
            NULL,
            NULL,
            NULL
        );
        PERFORM ven_raise_si_error(v_result);
    END LOOP;

    v_arr := CASE WHEN json_typeof(p_efectos->'bajas') = 'array' THEN p_efectos->'bajas' ELSE '[]'::JSON END;
    FOR v_item IN SELECT value FROM json_array_elements(v_arr)
    LOOP
        v_result := bal_dar_baja_balon(
            NULLIF(v_item->>'idBalon', '')::INTEGER,
            NULLIF(v_item->>'idMotivoBaja', '')::INTEGER,
            p_id_usuario,
            NULL,
            NULL,
            v_id_cliente,
            p_id_comprobante,
            v_serie,
            v_numero,
            NULLIF(v_item->>'montoVenta', '')::NUMERIC,
            NULLIF(TRIM(COALESCE(v_item->>'observacion', '')), ''),
            NULLIF(v_item->>'fechaBaja', '')::DATE,
            p_id_usuario
        );
        PERFORM ven_raise_si_error(v_result);
    END LOOP;
END;
$function$;

-- ---------------------------------------------------------------------------
-- funciones/ventas/ven_confirmar_entrega_mostrador.sql
-- ---------------------------------------------------------------------------
-- Pasa a poder del cliente los cilindros reservados de una venta de mostrador
DROP FUNCTION IF EXISTS public.ven_confirmar_entrega_mostrador (p_id_comprobante integer, p_id_usuario integer);

CREATE OR REPLACE FUNCTION public.ven_confirmar_entrega_mostrador (
  p_id_comprobante integer,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_cliente INTEGER;
    v_id_pend_envio INTEGER;
    v_id_en_poder INTEGER;
    v_actualizados INTEGER := 0;
    v_id_usuario_aprobacion INTEGER;
    v_id_baja INTEGER;
    v_id_usuario_solicita INTEGER;
    v_bajas_aprobadas INTEGER := 0;
    v_result JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT c.id_cliente,
           COALESCE(c.id_usuario_creacion, c.id_usuario_modificacion)
    INTO v_id_cliente, v_id_usuario_aprobacion
    FROM ven_comprobante c
    WHERE c.id = p_id_comprobante AND c.estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('error', 'La venta no existe o está anulada', 'registro', NULL);
    END IF;

    IF EXISTS (
        SELECT 1
        FROM doc_salida d
        JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
        WHERE d.id_venta = p_id_comprobante
          AND d.estado = 1
          AND UPPER(TRIM(ec.nombre)) <> 'ANULADA'
    ) THEN
        RETURN json_build_object(
            'error',
            'La venta tiene una orden de salida vigente: la entrega se cierra al culminar el reparto',
            'registro', NULL
        );
    END IF;

    SELECT lo.id INTO v_id_pend_envio
    FROM gen_lista_opciones lo
    JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'PENDIENTE_ENVIO' AND lo.estado = 1
    LIMIT 1;

    SELECT lo.id INTO v_id_en_poder
    FROM gen_lista_opciones lo
    JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'EN_PODER_CLIENTE' AND lo.estado = 1
    LIMIT 1;

    IF v_id_pend_envio IS NULL OR v_id_en_poder IS NULL THEN
        RETURN json_build_object(
            'error', 'Faltan los estados PENDIENTE_ENVIO o EN_PODER_CLIENTE en el catálogo EstadoBalon',
            'registro', NULL
        );
    END IF;

    UPDATE bal_balon b
    SET id_estado_balon = v_id_en_poder,
        id_cliente_ubicacion = COALESCE(b.id_cliente_ubicacion, v_id_cliente),
        id_almacen = NULL,
        id_usuario_modificacion = p_id_usuario,
        fecha_modificacion = NOW()
    FROM ven_comprobante_detalle d
    WHERE d.id_comprobante = p_id_comprobante
      AND d.estado = 1
      AND d.id_balon = b.id
      AND b.estado = 1
      AND b.id_estado_balon = v_id_pend_envio
      AND COALESCE(d.descripcion, '') !~* 'garant[ií]a';

    GET DIAGNOSTICS v_actualizados = ROW_COUNT;

    -- La venta dejó la baja comercial del cilindro PENDIENTE. Recién ahora que el
    -- cliente se lo lleva se aprueba: pasa a DADO_DE_BAJA y se registra su salida
    -- de kardex por venta. p_omitir_permiso evita exigir permisos de baja al
    -- usuario de mostrador, ya que la venta fue autorizada al emitirse.
    v_id_usuario_aprobacion := COALESCE(p_id_usuario, v_id_usuario_aprobacion);

    FOR v_id_baja, v_id_usuario_solicita IN
        SELECT bb.id, bb.id_usuario_solicita
        FROM bal_baja_balon bb
        INNER JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja
        INNER JOIN gen_lista lm ON lm.id = mb.id_lista
        WHERE bb.estado = 1
          AND bb.estado_aprobacion = 'PENDIENTE'
          AND bb.id_comprobante_venta = p_id_comprobante
          AND lm.nombre = 'MotivoBajaBalon'
          AND mb.nombre = 'VENDIDO'
        ORDER BY bb.id
    LOOP
        v_result := bal_aprobar_baja_balon(
            v_id_baja,
            COALESCE(v_id_usuario_aprobacion, v_id_usuario_solicita),
            p_id_usuario,
            TRUE
        );

        IF v_result->>'error' IS NOT NULL THEN
            RETURN json_build_object('error', v_result->>'error', 'registro', NULL);
        END IF;

        v_bajas_aprobadas := v_bajas_aprobadas + 1;
    END LOOP;

    RETURN json_build_object(
        'error', NULL,
        'registro', json_build_object(
            'id', p_id_comprobante,
            'balones_actualizados', v_actualizados,
            'bajas_aprobadas', v_bajas_aprobadas
        )
    );
END;
$function$;

-- ---------------------------------------------------------------------------
-- funciones/ventas/ven_cerrar_custodia_comprobante.sql
-- ---------------------------------------------------------------------------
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

-- ---------------------------------------------------------------------------
-- funciones/actividades/age_culminar_entrega.sql
-- ---------------------------------------------------------------------------
-- Cierra una entrega como REALIZADA verificando la custodia de los cilindros
DROP FUNCTION IF EXISTS public.age_culminar_entrega (p_id integer, p_id_usuario_auditoria integer);

CREATE OR REPLACE FUNCTION public.age_culminar_entrega(p_id integer, p_id_usuario_auditoria integer DEFAULT NULL::integer)
 RETURNS json
 LANGUAGE plpgsql
AS $function$
DECLARE
    v_act            RECORD;
    v_nombre_estado  VARCHAR;
    v_id_realizada   INTEGER;
    v_id_ok          INTEGER;
    v_id_observado   INTEGER;
    v_id_pend_envio  INTEGER;
    v_id_transito    INTEGER;
    v_id_en_poder    INTEGER;
    v_items          INTEGER;
    v_pendientes     INTEGER;
    v_observados     INTEGER;
    v_cilindros_tot  INTEGER := 0;
    v_cilindros_esp  INTEGER := 0;
    v_cilindros_upd  INTEGER := 0;
    v_id_trabajador_sesion INTEGER;
    v_id_disponible  INTEGER;
    v_es_traslado    BOOLEAN;
    v_id_venta       INTEGER;
    v_id_baja        INTEGER;
    v_bajas_aprobadas INTEGER := 0;
    v_result         JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT a.id, a.id_cliente, a.id_trabajador_responsable, a.id_usuario_responsable,
           a.id_comprobante, ds.id_venta,
           UPPER(TRIM(lo.nombre)) AS nombre_estado,
           ds.id_almacen_destino,
           UPPER(TRIM(tor.nombre)) AS tipo_orden
    INTO v_act
    FROM age_actividad a
    LEFT JOIN gen_lista_opciones lo ON lo.id = a.id_estado_actividad
    LEFT JOIN doc_salida ds ON ds.id = a.id_doc_salida AND ds.estado = 1
    LEFT JOIN gen_lista_opciones tor ON tor.id = ds.id_tipo_orden
    WHERE a.id = p_id AND a.estado = 1;

    -- Un traslado no termina en un cliente: el cilindro llega DISPONIBLE al
    -- almacén destino, que es donde el kardex ya lo dejó al generar la OS.
    v_es_traslado := COALESCE(v_act.tipo_orden, '') = 'TRASLADO';

    -- La venta puede venir directo en la actividad o a través de la orden de salida.
    v_id_venta := COALESCE(v_act.id_comprobante, v_act.id_venta);

    IF v_act.id IS NULL THEN
        RETURN json_build_object('error', 'La actividad no existe o esta anulada', 'registro', NULL);
    END IF;

    v_nombre_estado := v_act.nombre_estado;

    IF COALESCE(v_nombre_estado, '') <> 'EN_RUTA' THEN
        RETURN json_build_object(
            'error', 'Solo se puede culminar una entrega que este EN_RUTA',
            'registro', NULL
        );
    END IF;

    IF v_act.id_trabajador_responsable IS NULL AND v_act.id_usuario_responsable IS NULL THEN
        RETURN json_build_object(
            'error', 'Asigna un responsable antes de culminar la entrega',
            'registro', NULL
        );
    END IF;

    IF p_id_usuario_auditoria IS NULL THEN
        RETURN json_build_object(
            'error', 'Se requiere el usuario de sesion para culminar la entrega',
            'registro', NULL
        );
    END IF;

    SELECT u.id_trabajador INTO v_id_trabajador_sesion
    FROM auth_usuarios u
    WHERE u.id = p_id_usuario_auditoria AND u.estado = TRUE;

    IF NOT (
        (v_act.id_trabajador_responsable IS NOT NULL AND v_id_trabajador_sesion IS NOT NULL
            AND v_id_trabajador_sesion = v_act.id_trabajador_responsable)
        OR (v_act.id_usuario_responsable IS NOT NULL AND p_id_usuario_auditoria = v_act.id_usuario_responsable)
    ) THEN
        RETURN json_build_object(
            'error', 'Solo el responsable asignado (usuario de sesion) puede culminar esta entrega',
            'registro', NULL
        );
    END IF;

    SELECT lo.id INTO v_id_realizada
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE (l.nombre = 'EstadoActividad' OR l.id = 49)
      AND UPPER(TRIM(lo.nombre)) = 'REALIZADA' AND lo.estado = 1
    LIMIT 1;

    IF v_id_realizada IS NULL THEN
        RETURN json_build_object('error', 'No se encontro el estado REALIZADA en EstadoActividad', 'registro', NULL);
    END IF;

    SELECT lo.id INTO v_id_ok
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoVerificacionItem' AND lo.nombre = 'OK' AND lo.estado = 1 LIMIT 1;

    SELECT lo.id INTO v_id_observado
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoVerificacionItem' AND lo.nombre = 'CON_OBSERVACION' AND lo.estado = 1 LIMIT 1;

    SELECT
        COUNT(*),
        COUNT(*) FILTER (WHERE ai.id_estado_verificacion_llegada IS DISTINCT FROM v_id_ok
                           AND ai.id_estado_verificacion_llegada IS DISTINCT FROM v_id_observado),
        COUNT(*) FILTER (WHERE ai.id_estado_verificacion_llegada = v_id_observado)
    INTO v_items, v_pendientes, v_observados
    FROM age_actividad_item ai
    WHERE ai.id_actividad = p_id AND ai.estado = 1;

    IF v_pendientes > 0 THEN
        RETURN json_build_object(
            'error', format('Faltan %s item(s) por verificar en la llegada', v_pendientes),
            'registro', NULL
        );
    END IF;

    SELECT lo.id INTO v_id_pend_envio
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'PENDIENTE_ENVIO' AND lo.estado = 1
    LIMIT 1;

    SELECT lo.id INTO v_id_transito
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'EN_TRANSITO' AND lo.estado = 1
    LIMIT 1;

    SELECT lo.id INTO v_id_en_poder
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'EN_PODER_CLIENTE' AND lo.estado = 1
    LIMIT 1;

    SELECT lo.id INTO v_id_disponible
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'DISPONIBLE' AND lo.estado = 1
    LIMIT 1;

    IF v_id_en_poder IS NULL OR (v_es_traslado AND v_id_disponible IS NULL) THEN
        RETURN json_build_object(
            'error', CASE WHEN v_es_traslado
                THEN 'No se encontro el estado DISPONIBLE en catalogo EstadoBalon'
                ELSE 'No se encontro el estado EN_PODER_CLIENTE en catalogo EstadoBalon' END,
            'registro', NULL
        );
    END IF;

    IF v_es_traslado AND v_act.id_almacen_destino IS NULL THEN
        RETURN json_build_object(
            'error', 'El traslado no tiene almacen de destino',
            'registro', NULL
        );
    END IF;

    IF v_id_transito IS NULL AND v_id_pend_envio IS NULL THEN
        RETURN json_build_object(
            'error', 'Faltan estados EN_TRANSITO / PENDIENTE_ENVIO en catalogo EstadoBalon',
            'registro', NULL
        );
    END IF;

    SELECT
        -- Un cilindro puede estar en dos ítems (gas + venta de envase): se cuenta una vez,
        -- igual que el UPDATE de abajo, que lo actualiza una sola vez.
        COUNT(DISTINCT ai.id_balon) FILTER (WHERE ai.id_balon IS NOT NULL),
        COUNT(DISTINCT ai.id_balon) FILTER (
            WHERE ai.id_balon IS NOT NULL
              AND b.id_estado_balon IN (v_id_transito, v_id_pend_envio)
        )
    INTO v_cilindros_tot, v_cilindros_esp
    FROM age_actividad_item ai
    LEFT JOIN bal_balon b ON b.id = ai.id_balon AND b.estado = 1
    WHERE ai.id_actividad = p_id AND ai.estado = 1;

    IF v_cilindros_tot > 0 AND v_cilindros_esp < v_cilindros_tot THEN
        RETURN json_build_object(
            'error', format(
                'Faltan %s cilindro(s) en EN_TRANSITO o PENDIENTE_ENVIO para culminar la entrega (hay %s de %s)',
                v_cilindros_tot - v_cilindros_esp,
                v_cilindros_esp,
                v_cilindros_tot
            ),
            'registro', NULL
        );
    END IF;

    UPDATE bal_balon b
    SET id_estado_balon = CASE WHEN v_es_traslado THEN v_id_disponible ELSE v_id_en_poder END,
        id_cliente_ubicacion = CASE WHEN v_es_traslado THEN NULL
                                    ELSE COALESCE(b.id_cliente_ubicacion, v_act.id_cliente) END,
        id_almacen = CASE WHEN v_es_traslado THEN v_act.id_almacen_destino ELSE NULL END,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    FROM age_actividad_item ai
    WHERE ai.id_actividad = p_id
      AND ai.estado = 1
      AND ai.id_balon = b.id
      AND b.estado = 1
      AND b.id_estado_balon IN (v_id_transito, v_id_pend_envio);

    GET DIAGNOSTICS v_cilindros_upd = ROW_COUNT;

    IF v_cilindros_esp > 0 AND v_cilindros_upd <> v_cilindros_esp THEN
        RAISE EXCEPTION
            'No se actualizaron todos los cilindros a % (se esperaban %, se actualizaron %)',
            CASE WHEN v_es_traslado THEN 'DISPONIBLE' ELSE 'EN_PODER_CLIENTE' END,
            v_cilindros_esp, v_cilindros_upd;
    END IF;

    -- La venta deja la baja comercial del cilindro PENDIENTE. Al completar la
    -- entrega se aprueba: el cilindro queda DADO_DE_BAJA y se registra su salida
    -- de kardex por venta. p_omitir_permiso porque el repartidor no tiene por qué
    -- contar con permisos de baja; la venta ya fue autorizada al emitirse.
    IF NOT v_es_traslado AND v_id_venta IS NOT NULL THEN
        FOR v_id_baja IN
            SELECT bb.id
            FROM bal_baja_balon bb
            INNER JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja
            INNER JOIN gen_lista lm ON lm.id = mb.id_lista
            WHERE bb.estado = 1
              AND bb.estado_aprobacion = 'PENDIENTE'
              AND bb.id_comprobante_venta = v_id_venta
              AND lm.nombre = 'MotivoBajaBalon'
              AND mb.nombre = 'VENDIDO'
            ORDER BY bb.id
        LOOP
            v_result := bal_aprobar_baja_balon(
                v_id_baja,
                p_id_usuario_auditoria,
                p_id_usuario_auditoria,
                TRUE
            );

            IF v_result->>'error' IS NOT NULL THEN
                RAISE EXCEPTION '%', v_result->>'error';
            END IF;

            v_bajas_aprobadas := v_bajas_aprobadas + 1;
        END LOOP;
    END IF;

    UPDATE age_actividad
    SET id_estado_actividad = v_id_realizada,
        fecha_hora_cierre = NOW(),
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id AND estado = 1;

    RETURN age_obtener_actividad(p_id);
END;
$function$;

-- ---------------------------------------------------------------------------
-- funciones/dashboard/dash_balones_bajas_solicitadas.sql
-- ---------------------------------------------------------------------------
-- Dashboard: cantidad y detalle de solicitudes de baja de balones
DROP FUNCTION IF EXISTS public.dash_balones_bajas_solicitadas ();

CREATE OR REPLACE FUNCTION public.dash_balones_bajas_solicitadas () RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
  v_result JSON;
BEGIN
  SET TIME ZONE 'America/Lima';

  SELECT json_build_object(
    'cantidad', COUNT(*),
    'detalle', COALESCE(json_agg(
      json_build_object(
        'idBaja', bb.id,
        'idBalon', b.id,
        'codigoBalon', b.codigo_balon,
        'motivo', mb.nombre,
        'motivoDetalle', bb.motivo_detalle,
        'fechaBaja', bb.fecha_baja,
        'usuarioSolicita', us.nombre
      )
      ORDER BY bb.fecha_baja
    ), '[]'::json)
  )
  INTO v_result
  FROM bal_baja_balon bb
  JOIN bal_balon b ON b.id = bb.id_balon
  LEFT JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja
  LEFT JOIN auth_usuarios us ON us.id = bb.id_usuario_solicita
  WHERE bb.estado = 1
    AND bb.estado_aprobacion = 'PENDIENTE'
    -- La baja comercial de una venta POS se aprueba al entregar; no es una
    -- solicitud operativa pendiente de gestión.
    AND NOT (
      bb.id_comprobante_venta IS NOT NULL
      AND EXISTS (
        SELECT 1
        FROM gen_lista_opciones mbo
        INNER JOIN gen_lista lmo ON lmo.id = mbo.id_lista
        WHERE mbo.id = bb.id_motivo_baja
          AND lmo.nombre = 'MotivoBajaBalon'
          AND mbo.nombre = 'VENDIDO'
      )
    );

  RETURN v_result;
END;
$function$;

-- ---------------------------------------------------------------------------
-- funciones/dashboard/dash_obtener_solicitudes_baja.sql
-- ---------------------------------------------------------------------------
-- Lista paginada de solicitudes de baja pendientes de clientes y balones, con totales
DROP FUNCTION IF EXISTS public.dash_obtener_solicitudes_baja (p_limite integer, p_offset integer);

CREATE OR REPLACE FUNCTION public.dash_obtener_solicitudes_baja (
  p_limite integer DEFAULT 10,
  p_offset integer DEFAULT 0
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_total_clientes_pendientes BIGINT := 0;
    v_total_balones_pendientes BIGINT := 0;
    v_total_general BIGINT := 0;
    v_id_pendiente_cliente INTEGER;

    v_lista_balones JSON;
    v_lista_clientes JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT id INTO v_id_pendiente_cliente
    FROM gen_lista_opciones
    WHERE LOWER(nombre) = 'pendiente'
    LIMIT 1;

    SELECT COUNT(*) INTO v_total_clientes_pendientes
    FROM cli_baja_cliente
    WHERE estado = 1 
      AND (v_id_pendiente_cliente IS NULL OR id_estado_aprobacion = v_id_pendiente_cliente);

    SELECT COUNT(*) INTO v_total_balones_pendientes
    FROM bal_baja_balon bb
    WHERE bb.estado = 1 
      AND UPPER(bb.estado_aprobacion) = 'PENDIENTE'
      -- La baja comercial de una venta POS se aprueba al entregar; no es una
      -- solicitud operativa pendiente de gestión.
      AND NOT (
        bb.id_comprobante_venta IS NOT NULL
        AND EXISTS (
          SELECT 1
          FROM gen_lista_opciones mbo
          INNER JOIN gen_lista lmo ON lmo.id = mbo.id_lista
          WHERE mbo.id = bb.id_motivo_baja
            AND lmo.nombre = 'MotivoBajaBalon'
            AND mbo.nombre = 'VENDIDO'
        )
      );

    v_total_general := v_total_clientes_pendientes + v_total_balones_pendientes;

    SELECT COALESCE(json_agg(row_to_json(t)), '[]'::JSON) INTO v_lista_balones
    FROM (
        SELECT
            bb.id,
            bb.id_balon,
            b.codigo_balon AS cilindro,
            COALESCE(m.nombre, bb.motivo_detalle, '—') AS motivo,
            COALESCE(u.nombre, 'Sistema') AS solicitante,
            bb.fecha_baja,
            bb.fecha_creacion::DATE AS fecha_solicitado,
            bb.monto_venta AS monto,
            bb.estado_aprobacion AS estado,
            bb.motivo_detalle
        FROM bal_baja_balon bb
        INNER JOIN bal_balon b ON bb.id_balon = b.id
        LEFT JOIN gen_lista_opciones m ON bb.id_motivo_baja = m.id
        LEFT JOIN auth_usuarios u ON bb.id_usuario_solicita = u.id
        WHERE bb.estado = 1
          AND UPPER(bb.estado_aprobacion) = 'PENDIENTE'
          -- La baja comercial de una venta POS se aprueba al entregar; no se
          -- lista como solicitud pendiente de aprobación manual.
          AND NOT (
            bb.id_comprobante_venta IS NOT NULL
            AND EXISTS (
              SELECT 1
              FROM gen_lista_opciones mbo
              INNER JOIN gen_lista lmo ON lmo.id = mbo.id_lista
              WHERE mbo.id = bb.id_motivo_baja
                AND lmo.nombre = 'MotivoBajaBalon'
                AND mbo.nombre = 'VENDIDO'
            )
          )
        ORDER BY bb.fecha_creacion DESC
        LIMIT p_limite
        OFFSET p_offset
    ) t;

    SELECT COALESCE(json_agg(row_to_json(t)), '[]'::JSON) INTO v_lista_clientes
    FROM (
        SELECT
            cb.id,
            cb.id_cliente,
            COALESCE(c.razon_social, CONCAT(c.nombres, ' ', c.apellido_paterno)) AS cliente,
            COALESCE(m.nombre, cb.motivo_detalle, '—') AS motivo,
            COALESCE(u.nombre, 'Sistema') AS solicitante,
            cb.fecha_creacion::DATE AS fecha_solicitado,
            COALESCE(est.nombre, 'PENDIENTE') AS estado,
            cb.id_estado_aprobacion,
            cb.motivo_detalle
        FROM cli_baja_cliente cb
        INNER JOIN cli_clientes c ON cb.id_cliente = c.id
        LEFT JOIN gen_lista_opciones m ON cb.id_motivo_baja = m.id
        LEFT JOIN auth_usuarios u ON cb.id_usuario_solicita = u.id
        LEFT JOIN gen_lista_opciones est ON cb.id_estado_aprobacion = est.id
        WHERE cb.estado = 1
          AND (v_id_pendiente_cliente IS NULL OR cb.id_estado_aprobacion = v_id_pendiente_cliente)
        ORDER BY cb.fecha_creacion DESC
        LIMIT p_limite
        OFFSET p_offset
    ) t;

    RETURN json_build_object(
        'resumen', json_build_object(
            'totalGeneral', v_total_general,
            'totalClientesPendientes', v_total_clientes_pendientes,
            'totalBalonesPendientes', v_total_balones_pendientes
        ),
        'balones', json_build_object(
            'registros', v_lista_balones,
            'totalPendientes', v_total_balones_pendientes
        ),
        'clientes', json_build_object(
            'registros', v_lista_clientes,
            'totalPendientes', v_total_clientes_pendientes
        )
    );
END;
$function$;

-- 2) Reparación de datos de casos ya bloqueados.
DO $$
DECLARE
    v_id_pendiente_envio INTEGER;
BEGIN
    SELECT lo.id
    INTO v_id_pendiente_envio
    FROM gen_lista_opciones lo
    INNER JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon'
      AND UPPER(TRIM(lo.nombre)) = 'PENDIENTE_ENVIO'
      AND lo.estado = 1
    LIMIT 1;

    IF v_id_pendiente_envio IS NULL THEN
        RAISE NOTICE 'Reparación omitida: no existe el estado PENDIENTE_ENVIO';
        RETURN;
    END IF;

    CREATE TEMP TABLE IF NOT EXISTS tmp_repair_baja_venta (
        id_balon INTEGER PRIMARY KEY,
        id_baja INTEGER NOT NULL,
        id_almacen_destino INTEGER
    ) ON COMMIT DROP;

    TRUNCATE tmp_repair_baja_venta;

    INSERT INTO tmp_repair_baja_venta (id_balon, id_baja, id_almacen_destino)
    WITH candidatos AS (
        -- Repartos vigentes. Incluye actividades creadas desde la venta sin OS.
        SELECT b.id AS id_balon,
               bb.id AS id_baja,
               COALESCE(ds.id_almacen, c.id_almacen) AS id_almacen_destino
        FROM bal_baja_balon bb
        INNER JOIN bal_balon b ON b.id = bb.id_balon AND b.estado = 1
        INNER JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
        INNER JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja
        INNER JOIN gen_lista lm ON lm.id = mb.id_lista
        INNER JOIN ven_comprobante c ON c.id = bb.id_comprobante_venta AND c.estado = 1
        INNER JOIN age_actividad a ON a.estado = 1
        INNER JOIN age_actividad_item ai
            ON ai.id_actividad = a.id
           AND ai.estado = 1
           AND ai.id_balon = b.id
        INNER JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
        LEFT JOIN doc_salida ds ON ds.id = a.id_doc_salida AND ds.estado = 1
        LEFT JOIN gen_lista_opciones ec ON ec.id = ds.id_estado_ciclo
        WHERE bb.estado = 1
          AND UPPER(TRIM(bb.estado_aprobacion)) = 'APROBADA'
          AND bb.id_comprobante_venta IS NOT NULL
          AND UPPER(TRIM(eb.nombre)) = 'DADO_DE_BAJA'
          AND lm.nombre = 'MotivoBajaBalon'
          AND UPPER(TRIM(mb.nombre)) = 'VENDIDO'
          AND UPPER(TRIM(ea.nombre)) NOT IN ('REALIZADA', 'CANCELADA', 'CANCELADO')
          AND COALESCE(UPPER(TRIM(ec.nombre)), '') <> 'ANULADA'
          AND (
              a.id_comprobante = bb.id_comprobante_venta
              OR ds.id_venta = bb.id_comprobante_venta
          )

        UNION ALL

        -- Ventas con orden de salida vigente y sin ninguna actividad vigente
        -- (ni reparto pendiente ni entregada). Si la actividad existe y está
        -- REALIZADA, la venta ya se entregó y no debe repararse.
        SELECT b.id,
               bb.id,
               COALESCE(ds.id_almacen, c.id_almacen)
        FROM doc_salida ds
        INNER JOIN ven_comprobante c ON c.id = ds.id_venta AND c.estado = 1
        INNER JOIN gen_lista_opciones ec ON ec.id = ds.id_estado_ciclo
        INNER JOIN bal_baja_balon bb
            ON bb.id_comprobante_venta = ds.id_venta
           AND bb.estado = 1
           AND UPPER(TRIM(bb.estado_aprobacion)) = 'APROBADA'
        INNER JOIN bal_balon b ON b.id = bb.id_balon AND b.estado = 1
        INNER JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
        INNER JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja
        INNER JOIN gen_lista lm ON lm.id = mb.id_lista
        WHERE ds.estado = 1
          AND UPPER(TRIM(ec.nombre)) <> 'ANULADA'
          AND UPPER(TRIM(eb.nombre)) = 'DADO_DE_BAJA'
          AND lm.nombre = 'MotivoBajaBalon'
          AND UPPER(TRIM(mb.nombre)) = 'VENDIDO'
          AND NOT EXISTS (
              SELECT 1
              FROM age_actividad a2
              LEFT JOIN gen_lista_opciones ea2 ON ea2.id = a2.id_estado_actividad
              WHERE a2.id_doc_salida = ds.id
                AND a2.estado = 1
                AND COALESCE(UPPER(TRIM(ea2.nombre)), '') NOT IN ('CANCELADA', 'CANCELADO')
          )
    ),
    destino AS (
        SELECT id_balon,
               MAX(id_baja) AS id_baja,
               MAX(id_almacen_destino) AS id_almacen_destino
        FROM candidatos
        GROUP BY id_balon
    )
    SELECT id_balon, id_baja, id_almacen_destino
    FROM destino;

    UPDATE bal_balon b
    SET id_estado_balon = v_id_pendiente_envio,
        id_almacen = COALESCE(t.id_almacen_destino, b.id_almacen),
        id_cliente_ubicacion = NULL,
        fecha_modificacion = NOW()
    FROM tmp_repair_baja_venta t
    WHERE b.id = t.id_balon
      AND b.estado = 1;

    UPDATE bal_baja_balon bb
    SET estado_aprobacion = 'PENDIENTE',
        id_usuario_autoriza = NULL,
        fecha_autorizacion = NULL,
        id_movimiento = NULL,
        fecha_modificacion = NOW()
    FROM tmp_repair_baja_venta t
    WHERE bb.id = t.id_baja
      AND bb.estado = 1
      AND UPPER(TRIM(bb.estado_aprobacion)) = 'APROBADA';

    RAISE NOTICE 'Cilindros vendidos liberados a PENDIENTE_ENVIO: %',
        (SELECT COUNT(*) FROM tmp_repair_baja_venta);
END $$;

COMMIT;
