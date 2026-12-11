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
