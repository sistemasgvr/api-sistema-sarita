-- Eliminar una boleta/factura emitida desde una VSD/NV vigente ya no borra la venta.
--  * Antes: ven_eliminar_comprobante revertía el kardex y daba de baja la cuenta por cobrar
--    que la conversión había pasado de la VSD a la boleta. La VSD quedaba vigente pero sin
--    crédito en Finanzas, con el stock devuelto y los cilindros como DISPONIBLE en almacén
--    (caso VSD01-00000240 / B002-00000184, 30/11/2026).
--  * Ahora: la cuenta por cobrar (y sus cuotas/pagos), los movimientos de inventario que
--    nacieron con la VSD y sus cilindros vuelven a la VSD. Solo se revierte lo propio de la
--    boleta (ajustes de la conversión).
--  * ven_listar_comprobantes expone credito_monto / credito_saldo / credito_abonado para la
--    advertencia del modal de eliminación.
-- Solo reemplaza dos funciones (mismas firmas). Idempotente.
BEGIN;

-- Elimina (lógicamente) comprobante
DROP FUNCTION IF EXISTS public.ven_eliminar_comprobante (p_id integer, p_id_usuario_auditoria integer);

CREATE OR REPLACE FUNCTION public.ven_eliminar_comprobante (
  p_id integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_estado_sunat VARCHAR;
    v_rev JSON;
    v_anul JSON;
    v_serie VARCHAR;
    v_numero VARCHAR;
    v_os_id INTEGER;
    v_id_almacen_venta INTEGER;
    -- Boleta/factura emitida desde una venta sin documento (VSD/NV) vigente
    v_id_vsd INTEGER;
    v_ref_vsd VARCHAR;
    v_tipo_doc_actual VARCHAR;
    v_tipo_doc_vsd VARCHAR;
    v_id_tipo_doc_actual INTEGER;
    v_id_tipo_doc_vsd INTEGER;
    v_fecha_creacion ven_comprobante.fecha_creacion%TYPE;
    v_cuentas_devueltas INTEGER := 0;
BEGIN
    SET TIME ZONE 'America/Lima';

    PERFORM 1 FROM ven_comprobante WHERE id = p_id AND estado = 1 FOR UPDATE;
    IF NOT FOUND THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id);
    END IF;

    IF EXISTS (SELECT 1 FROM ven_vsd_operacion WHERE id_comprobante=p_id AND tipo='CAMBIO_BALON' AND datos->>'tipoOperacion'='CAMBIO') THEN
        RAISE EXCEPTION 'La venta tiene cambios físicos registrados. No se puede eliminar ni restaurar automáticamente su inventario original';
    END IF;

    SELECT es.nombre, c.serie, c.numero, c.id_almacen
    INTO v_estado_sunat, v_serie, v_numero, v_id_almacen_venta
    FROM ven_comprobante c
    LEFT JOIN gen_lista_opciones es ON c.id_estado_sunat = es.id
    WHERE c.id = p_id AND c.estado = 1;

    IF v_estado_sunat IN ('ACEPTADO', 'BAJA') THEN
        RETURN json_build_object(
            'eliminado', FALSE,
            'id', p_id,
            'error', 'No se puede eliminar un comprobante ya aceptado por SUNAT. Use nota de crédito o comunicación de baja.'
        );
    END IF;

    IF EXISTS (
        SELECT 1
        FROM ven_comprobante
        WHERE id_comprobante_origen = p_id
          AND estado = 1
    ) THEN
        RETURN json_build_object(
            'eliminado', FALSE,
            'id', p_id,
            'error', 'No se puede eliminar el comprobante porque tiene documentos derivados (boleta/factura/nota)'
        );
    END IF;

    IF EXISTS (
        SELECT 1
        FROM doc_salida d
        JOIN age_actividad a ON a.id_doc_salida = d.id AND a.estado = 1
        JOIN gen_lista_opciones ta ON ta.id = a.id_tipo_actividad
        LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
        WHERE d.id_venta = p_id
          AND d.estado = 1
          AND UPPER(TRIM(ta.nombre)) = 'REPARTO'
          AND UPPER(TRIM(COALESCE(ea.nombre, ''))) = 'REALIZADA'
    ) THEN
        RETURN json_build_object(
            'eliminado', FALSE,
            'id', p_id,
            'error',
            'La entrega de esta venta ya fue realizada y los cilindros están en poder del cliente; '
            || 'no se puede anular. Emite una nota de crédito y registra la devolución.'
        );
    END IF;

    -- Boleta/factura emitida desde una VSD/NV que sigue vigente: al convertir,
    -- ven_crear_comprobante pasó a este comprobante la cuenta por cobrar y los
    -- movimientos de inventario de la VSD. Eliminarlo no deshace la venta (la
    -- VSD sigue viva), así que esos efectos vuelven a la VSD en vez de darse de
    -- baja: la cuenta queda activa y el kardex/cilindros siguen con el cliente.
    SELECT
        co.id,
        co.serie || '-' || co.numero,
        ven_resolver_tipo_documento_ref(tc.descripcion, COALESCE(tv.nombre, 'VENTA')),
        ven_resolver_tipo_documento_ref(tco.descripcion, COALESCE(tv.nombre, 'VENTA')),
        c.fecha_creacion
    INTO v_id_vsd, v_ref_vsd, v_tipo_doc_actual, v_tipo_doc_vsd, v_fecha_creacion
    FROM ven_comprobante c
    JOIN gen_lista_opciones tc ON tc.id = c.id_tipo_comprobante
    LEFT JOIN gen_lista_opciones tv ON tv.id = c.id_tipo_venta
    JOIN ven_comprobante co ON co.id = c.id_comprobante_origen AND co.estado = 1
    JOIN gen_lista_opciones tco ON tco.id = co.id_tipo_comprobante
    WHERE c.id = p_id
      AND tc.descripcion IN ('01', '03')
      AND UPPER(COALESCE(tco.descripcion, '')) IN ('NV', 'VSD');

    IF v_id_vsd IS NOT NULL THEN
        PERFORM 1 FROM ven_comprobante WHERE id = v_id_vsd FOR UPDATE;

        -- Cabecera y cuotas (si es plan) vuelven a apuntar a la VSD, con sus pagos.
        UPDATE fin_cuenta
        SET id_comprobante_venta = v_id_vsd,
            numero_comprobante = v_ref_vsd,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_comprobante_venta = p_id
          AND estado = 1;
        GET DIAGNOSTICS v_cuentas_devueltas = ROW_COUNT;

        SELECT lo.id INTO v_id_tipo_doc_actual
        FROM gen_lista_opciones lo
        JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'TipoDocumentoRef' AND lo.nombre = v_tipo_doc_actual AND lo.estado = 1
        LIMIT 1;

        SELECT lo.id INTO v_id_tipo_doc_vsd
        FROM gen_lista_opciones lo
        JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'TipoDocumentoRef' AND lo.nombre = v_tipo_doc_vsd AND lo.estado = 1
        LIMIT 1;

        IF v_id_tipo_doc_actual IS NULL OR v_id_tipo_doc_vsd IS NULL THEN
            RAISE EXCEPTION 'Tipo de documento de inventario no configurado (% / %)', v_tipo_doc_actual, v_tipo_doc_vsd;
        END IF;

        -- Solo los movimientos que nacieron con la VSD (creados antes que este
        -- comprobante). Los ajustes de la conversión y lo propio de este
        -- comprobante se revierten abajo con ven_revertir_efectos_comprobante.
        UPDATE inv_movimiento
        SET id_documento_origen = v_id_vsd,
            id_tipo_documento_origen = v_id_tipo_doc_vsd,
            glosa = LEFT(format(
                'Salida por venta %s (vuelve de %s-%s eliminada)',
                v_ref_vsd, COALESCE(v_serie, ''), COALESCE(v_numero, p_id::text)
            ), 300),
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_tipo_documento_origen = v_id_tipo_doc_actual
          AND id_documento_origen = p_id
          AND estado = 1
          AND fecha_creacion < v_fecha_creacion;
    END IF;

    FOR v_os_id IN
        SELECT d.id
        FROM doc_salida d
        JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
        WHERE d.id_venta = p_id
          AND d.estado = 1
          AND ec.nombre <> 'ANULADA'
    LOOP
        v_anul := doc_anular_salida(
            v_os_id,
            format('Venta %s-%s anulada', COALESCE(v_serie, ''), COALESCE(v_numero, p_id::text)),
            p_id_usuario_auditoria
        );
        IF v_anul->>'error' IS NOT NULL THEN
            RAISE EXCEPTION '%', v_anul->>'error';
        END IF;

        -- doc_anular_salida registra ENTRADA_DEVOLUCION para los cilindros que
        -- ya tenían su salida con la venta. Al ELIMINAR la venta esa salida se
        -- revierte abajo (ven_revertir_efectos_comprobante), así que la entrada
        -- también se deshace para no dejarla huérfana en el historial.
        v_anul := inv_revertir_por_documento(
            'ORDEN_SALIDA', v_os_id, p_id_usuario_auditoria, NULL, 'ENTRADA_DEVOLUCION', 'BALON'
        );
        IF v_anul->>'error' IS NOT NULL THEN
            RAISE EXCEPTION '%', v_anul->>'error';
        END IF;
    END LOOP;

    UPDATE bal_balon b
    SET id_estado_balon = lo_disp.id,
        id_almacen = COALESCE(b.id_almacen, v_id_almacen_venta),
        id_cliente_ubicacion = NULL,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    FROM ven_comprobante_detalle d
    CROSS JOIN LATERAL (
        SELECT lo.id
        FROM gen_lista_opciones lo
        JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'DISPONIBLE' AND lo.estado = 1
        LIMIT 1
    ) lo_disp
    CROSS JOIN gen_lista_opciones eb
    WHERE d.id_comprobante = p_id
      AND d.estado = 1
      AND d.id_balon = b.id
      AND eb.id = b.id_estado_balon
      AND b.estado = 1
      AND COALESCE(d.descripcion, '') !~* 'garant[ií]a'
      AND lo_disp.id IS NOT NULL
      AND UPPER(TRIM(eb.nombre)) IN ('PENDIENTE_ENVIO', 'EN_PODER_CLIENTE')
      -- Los cilindros que también están en la VSD vigente siguen con esa venta.
      AND NOT EXISTS (
          SELECT 1
          FROM ven_comprobante_detalle od
          WHERE v_id_vsd IS NOT NULL
            AND od.id_comprobante = v_id_vsd
            AND od.estado = 1
            AND od.id_balon = b.id
      );

    v_rev := ven_revertir_efectos_comprobante(p_id, p_id_usuario_auditoria, TRUE);
    IF COALESCE(v_rev->>'ok', 'false') <> 'true' THEN
        RAISE EXCEPTION '%', COALESCE(v_rev->>'error', 'No se pudieron revertir los efectos del comprobante');
    END IF;

    UPDATE ven_comprobante_detalle
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_comprobante = p_id AND estado = 1;

    UPDATE ven_cuotas
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_comprobante = p_id AND estado = 1;

    UPDATE ven_comprobante_pago
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_comprobante = p_id AND estado = 1;

    UPDATE ven_comprobante
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id AND estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id);
    END IF;

    RETURN json_build_object(
        'eliminado', TRUE,
        'id', p_id,
        'id_comprobante_origen', v_id_vsd,
        'comprobante_origen', v_ref_vsd,
        'cuentas_devueltas', v_cuentas_devueltas
    );
EXCEPTION WHEN OTHERS THEN
    RETURN json_build_object('eliminado', FALSE, 'id', p_id, 'error', SQLERRM);
END;
$function$;

-- Lista comprobantes con filtros y paginación
DROP FUNCTION IF EXISTS public.ven_listar_comprobantes (
  p_busqueda character varying,
  p_limite integer,
  p_offset integer,
  p_id_tipo_comprobante integer,
  p_id_cliente integer,
  p_id_estado integer,
  p_id_estado_sunat integer,
  p_fecha_desde date,
  p_fecha_hasta date,
  p_serie character varying,
  p_solo_activos integer
);

CREATE OR REPLACE FUNCTION public.ven_listar_comprobantes (
  p_busqueda character varying DEFAULT ''::character varying,
  p_limite integer DEFAULT 10,
  p_offset integer DEFAULT 0,
  p_id_tipo_comprobante integer DEFAULT NULL::integer,
  p_id_cliente integer DEFAULT NULL::integer,
  p_id_estado integer DEFAULT NULL::integer,
  p_id_estado_sunat integer DEFAULT NULL::integer,
  p_fecha_desde date DEFAULT NULL::date,
  p_fecha_hasta date DEFAULT NULL::date,
  p_serie character varying DEFAULT NULL::character varying,
  p_solo_activos integer DEFAULT 1
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_registros JSON;
    v_total BIGINT;
    v_busqueda TEXT;
    v_busqueda_norm TEXT;
    v_busqueda_sin_guion TEXT;
BEGIN
    SET TIME ZONE 'America/Lima';

    v_busqueda := TRIM(COALESCE(p_busqueda, ''));
    v_busqueda_norm := LOWER(REPLACE(REPLACE(v_busqueda, ' ', ''), '/', '-'));
    v_busqueda_sin_guion := REPLACE(v_busqueda_norm, '-', '');

    SELECT COUNT(*) INTO v_total
    FROM ven_comprobante c
    LEFT JOIN cli_clientes cl ON c.id_cliente = cl.id
    LEFT JOIN ven_comprobante co ON c.id_comprobante_origen = co.id
    WHERE (p_solo_activos IS NULL OR c.estado = p_solo_activos)
      AND (p_id_tipo_comprobante IS NULL OR c.id_tipo_comprobante = p_id_tipo_comprobante)
      AND (p_id_cliente IS NULL OR c.id_cliente = p_id_cliente)
      AND (p_id_estado IS NULL OR c.id_estado = p_id_estado)
      AND (p_id_estado_sunat IS NULL OR c.id_estado_sunat = p_id_estado_sunat)
      AND (p_fecha_desde IS NULL OR c.fecha >= p_fecha_desde)
      AND (p_fecha_hasta IS NULL OR c.fecha <= p_fecha_hasta)
      AND (p_serie IS NULL OR p_serie = '' OR c.serie = TRIM(p_serie))
      AND (
          v_busqueda = ''
          OR LOWER(c.serie) LIKE '%' || v_busqueda_norm || '%'
          OR LOWER(c.numero) LIKE '%' || v_busqueda_norm || '%'
          OR LOWER(c.serie || '-' || c.numero) LIKE '%' || v_busqueda_norm || '%'
          OR LOWER(c.serie || c.numero) LIKE '%' || v_busqueda_sin_guion || '%'
          OR LOWER(COALESCE(co.serie, '')) LIKE '%' || v_busqueda_norm || '%'
          OR LOWER(COALESCE(co.numero, '')) LIKE '%' || v_busqueda_norm || '%'
          OR LOWER(COALESCE(co.serie, '') || '-' || COALESCE(co.numero, '')) LIKE '%' || v_busqueda_norm || '%'
          OR gen_texto_coincide(cli_texto_busqueda(cl), v_busqueda)
          OR gen_texto_coincide(COALESCE(cl.numero_documento, ''), v_busqueda)
          OR gen_texto_coincide(COALESCE(c.glosa, ''), v_busqueda)
      );

    SELECT COALESCE(json_agg(row_to_json(t)), '[]'::JSON) INTO v_registros
    FROM (
        SELECT
            c.id,
            c.id_tipo_comprobante,
            tc.nombre AS nombre_tipo_comprobante,
            tc.descripcion AS codigo_tipo_comprobante,
            c.serie,
            c.numero,
            c.fecha,
            c.fecha_venta,
            c.id_cliente,
            COALESCE(
                cl.razon_social,
                TRIM(CONCAT_WS(' ', cl.nombres, cl.apellido_paterno, cl.apellido_materno))
            ) AS nombre_cliente,
            cl.numero_documento AS documento_cliente,
            c.id_estado,
            ed.nombre AS nombre_estado,
            c.id_estado_sunat,
            es.nombre AS nombre_estado_sunat,
            c.id_comprobante_origen,
            co.serie AS serie_comprobante_origen,
            co.numero AS numero_comprobante_origen,
            tc_origen.descripcion AS codigo_tipo_comprobante_origen,
            tc_origen.nombre AS nombre_tipo_comprobante_origen,
            cd.id AS id_comprobante_destino,
            cd.serie AS serie_comprobante_destino,
            cd.numero AS numero_comprobante_destino,
            tc_destino.descripcion AS codigo_tipo_comprobante_destino,
            tc_destino.nombre AS nombre_tipo_comprobante_destino,
            c.id_motivo_nota,
            mn.nombre AS nombre_motivo_nota,
            mn.descripcion AS codigo_motivo_nota,
            c.total_importe,
            c.id_moneda,
            mo.nombre AS nombre_moneda,
            act.id AS id_actividad,
            act.titulo AS titulo_actividad,
            act.nombre_tipo_actividad,
            act.nombre_estado_actividad,
            (act.id IS NOT NULL) AS tiene_actividad,
            docsal.id AS id_doc_salida,
            docsal.numero AS numero_doc_salida,
            -- Cuenta por cobrar vigente del comprobante (null = sin crédito activo).
            cxc.monto AS credito_monto,
            cxc.saldo AS credito_saldo,
            cxc.abonado AS credito_abonado,
            c.estado,
            c.fecha_creacion,
            (
                SELECT COUNT(*)::INTEGER
                FROM ven_comprobante_detalle d
                WHERE d.id_comprobante = c.id AND d.estado = 1
            ) AS total_detalles
        FROM ven_comprobante c
        LEFT JOIN gen_lista_opciones tc ON c.id_tipo_comprobante = tc.id
        LEFT JOIN ven_comprobante co ON c.id_comprobante_origen = co.id
        LEFT JOIN gen_lista_opciones tc_origen ON co.id_tipo_comprobante = tc_origen.id
        LEFT JOIN LATERAL (
            SELECT d.id, d.serie, d.numero, d.id_tipo_comprobante
            FROM ven_comprobante d
            WHERE d.id_comprobante_origen = c.id AND d.estado = 1
            ORDER BY d.id DESC
            LIMIT 1
        ) cd ON TRUE
        LEFT JOIN gen_lista_opciones tc_destino ON cd.id_tipo_comprobante = tc_destino.id
        LEFT JOIN gen_lista_opciones mn ON c.id_motivo_nota = mn.id
        LEFT JOIN cli_clientes cl ON c.id_cliente = cl.id
        LEFT JOIN gen_lista_opciones ed ON c.id_estado = ed.id
        LEFT JOIN gen_lista_opciones es ON c.id_estado_sunat = es.id
        LEFT JOIN gen_lista_opciones mo ON c.id_moneda = mo.id
        LEFT JOIN LATERAL (
            SELECT
                a.id,
                a.titulo,
                ta.nombre AS nombre_tipo_actividad,
                ea.nombre AS nombre_estado_actividad
            FROM age_actividad a
            LEFT JOIN gen_lista_opciones ta ON ta.id = a.id_tipo_actividad
            LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
            WHERE (
                    a.id_comprobante = c.id
                    OR a.id_doc_salida IN (
                        SELECT ds.id
                        FROM doc_salida ds
                        WHERE ds.id_venta = c.id AND ds.estado = 1
                    )
                  )
              AND a.estado = 1
              AND COALESCE(UPPER(TRIM(ea.nombre)), '') NOT IN ('CANCELADA', 'CANCELADO')
            ORDER BY a.id DESC
            LIMIT 1
        ) act ON TRUE
        LEFT JOIN LATERAL (
            SELECT d.id, d.numero
            FROM doc_salida d
            JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
            WHERE d.id_venta = c.id
              AND d.estado = 1
              AND ec.nombre <> 'ANULADA'
            ORDER BY d.id DESC
            LIMIT 1
        ) docsal ON TRUE
        LEFT JOIN LATERAL (
            SELECT
                SUM(fc.monto_pendiente) AS monto,
                SUM(fc.monto_saldo) AS saldo,
                SUM(fc.monto_abonado) AS abonado
            FROM fin_cuenta fc
            WHERE fc.id_comprobante_venta = c.id
              AND fc.estado = 1
              AND fc.id_cuenta_padre IS NULL
        ) cxc ON TRUE
        WHERE (p_solo_activos IS NULL OR c.estado = p_solo_activos)
          AND (p_id_tipo_comprobante IS NULL OR c.id_tipo_comprobante = p_id_tipo_comprobante)
          AND (p_id_cliente IS NULL OR c.id_cliente = p_id_cliente)
          AND (p_id_estado IS NULL OR c.id_estado = p_id_estado)
          AND (p_id_estado_sunat IS NULL OR c.id_estado_sunat = p_id_estado_sunat)
          AND (p_fecha_desde IS NULL OR c.fecha >= p_fecha_desde)
          AND (p_fecha_hasta IS NULL OR c.fecha <= p_fecha_hasta)
          AND (p_serie IS NULL OR p_serie = '' OR c.serie = TRIM(p_serie))
          AND (
              v_busqueda = ''
              OR LOWER(c.serie) LIKE '%' || v_busqueda_norm || '%'
              OR LOWER(c.numero) LIKE '%' || v_busqueda_norm || '%'
              OR LOWER(c.serie || '-' || c.numero) LIKE '%' || v_busqueda_norm || '%'
              OR LOWER(c.serie || c.numero) LIKE '%' || v_busqueda_sin_guion || '%'
              OR LOWER(COALESCE(co.serie, '')) LIKE '%' || v_busqueda_norm || '%'
              OR LOWER(COALESCE(co.numero, '')) LIKE '%' || v_busqueda_norm || '%'
              OR LOWER(COALESCE(co.serie, '') || '-' || COALESCE(co.numero, '')) LIKE '%' || v_busqueda_norm || '%'
              OR gen_texto_coincide(cli_texto_busqueda(cl), v_busqueda)
              OR gen_texto_coincide(COALESCE(cl.numero_documento, ''), v_busqueda)
              OR gen_texto_coincide(COALESCE(c.glosa, ''), v_busqueda)
          )
        ORDER BY c.fecha DESC, c.id DESC
        LIMIT p_limite
        OFFSET p_offset
    ) t;

    RETURN json_build_object('registros', v_registros, 'total', v_total);
END;
$function$;

COMMIT;
