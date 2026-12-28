-- Mensaje al eliminar una venta sin documento (VSD) con la entrega ya realizada.
--  * Antes pedía emitir una nota de crédito, que una VSD no admite.
--  * Ahora distingue: eliminar es para ventas sin entregar; si ya se entregó, va en Ventas → Devoluciones.
--  * El bloqueo no cambia. Boletas y facturas conservan su mensaje.
-- Solo reemplaza ven_eliminar_comprobante (misma firma). Idempotente.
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

    -- [devoluciones] Con devoluciones vigentes no se elimina: primero se anulan.
    IF ven_devoluciones_vigentes(p_id) IS NOT NULL THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id, 'error',
            format('La venta tiene devoluciones vigentes (%s): anúlalas antes de eliminarla', ven_devoluciones_vigentes(p_id)));
    END IF;
    -- [/devoluciones]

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
            -- Una VSD no admite nota de crédito: la entrega terminada se corrige con una devolución.
            CASE WHEN EXISTS (
                SELECT 1
                FROM ven_comprobante c
                JOIN gen_lista_opciones tc ON tc.id = c.id_tipo_comprobante
                WHERE c.id = p_id AND UPPER(COALESCE(tc.descripcion, '')) = 'VSD'
            )
            THEN 'Esta venta ya fue entregada y no se puede eliminar: eliminar es solo para ventas sin entregar. '
                || 'Si el cliente devuelve o se le reembolsa, regístralo en Ventas → Devoluciones.'
            ELSE 'La entrega de esta venta ya fue realizada y los cilindros están en poder del cliente; '
                || 'no se puede anular. Emite una nota de crédito y registra la devolución.'
            END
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

COMMIT;
