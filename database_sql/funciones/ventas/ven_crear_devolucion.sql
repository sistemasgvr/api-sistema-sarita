-- Registra una devolución interna (sin SUNAT): reingresa productos, gas y balones,
-- y entrega el monto al cliente con un medio de pago; todo reembolso queda como gasto de la devolución.
-- La garantía de un balón prestado que regresa se devuelve con el mismo medio (movimiento
-- DEVOLUCION de la garantía, no es gasto); datos_reversion guarda el movimiento para anularlo.
DROP FUNCTION IF EXISTS public.ven_crear_devolucion (p_datos jsonb, p_id_usuario integer);

CREATE OR REPLACE FUNCTION public.ven_crear_devolucion (
  p_datos jsonb,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_comprobante INTEGER := NULLIF(p_datos->>'idComprobante', '')::INTEGER;
    v_fecha DATE := COALESCE(NULLIF(p_datos->>'fecha', '')::DATE, CURRENT_DATE);
    v_monto NUMERIC(12,2) := fin_redondear_monto(COALESCE(NULLIF(p_datos->>'monto', '')::NUMERIC, 0));
    v_id_medio INTEGER := NULLIF(p_datos->>'idMedioPago', '')::INTEGER;
    v_id_cuenta_bancaria INTEGER := NULLIF(p_datos->>'idCuentaBancaria', '')::INTEGER;
    v_numero_operacion VARCHAR := NULLIF(TRIM(p_datos->>'numeroOperacion'), '');
    v_observacion VARCHAR := NULLIF(TRIM(p_datos->>'observacion'), '');
    v_id_motivo INTEGER := NULLIF(p_datos->>'idMotivo', '')::INTEGER;
    v_id_almacen INTEGER;
    v_info JSON;
    v_comp JSON;
    v_linea_in JSONB;
    v_linea JSON;
    v_cantidad NUMERIC(12,4);
    v_devolver_balon BOOLEAN;
    v_lineas_validas JSONB := '[]'::JSONB;
    v_aplicado NUMERIC(12,2);
    v_reembolso NUMERIC(12,2);
    v_es_efectivo BOOLEAN := FALSE;
    v_id_gasto INTEGER;
    v_err TEXT;
    v_id INTEGER;
    v_codigo VARCHAR;
    v_ref_comp VARCHAR;
    v_id_det INTEGER;
    v_r JSON;
    v_reversion JSONB;
    v_id_cliente INTEGER;
    v_id_sucursal INTEGER;
    v_glosa VARCHAR(300);
    v_id_estado_devuelto INTEGER;
    v_id_estado_finalizado INTEGER;
    v_balon RECORD;
    v_saldo NUMERIC(12,2);
    v_gar_linea NUMERIC(12,2);
    v_garantia_total NUMERIC(12,2) := 0;
    v_id_garantia INTEGER;
    v_id_mov_garantia INTEGER;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF v_id_comprobante IS NULL THEN
        RETURN json_build_object('error', 'Indica el comprobante de la devolución', 'registro', NULL);
    END IF;

    -- Serializa devoluciones concurrentes del mismo comprobante antes de leer saldos.
    PERFORM 1 FROM ven_comprobante WHERE id = v_id_comprobante FOR UPDATE;

    v_info := ven_obtener_comprobante_para_devolucion(v_id_comprobante);
    IF v_info->>'error' IS NOT NULL THEN
        RETURN v_info;
    END IF;
    v_comp := v_info->'registro'->'comprobante';
    v_id_cliente := (v_comp->>'idCliente')::INTEGER;
    v_id_sucursal := NULLIF(v_comp->>'idSucursal', '')::INTEGER;
    v_id_almacen := COALESCE(NULLIF(p_datos->>'idAlmacen', '')::INTEGER, NULLIF(v_comp->>'idAlmacen', '')::INTEGER);
    v_ref_comp := (v_comp->>'serie') || '-' || (v_comp->>'numero');

    -- Validación de líneas contra los máximos calculados.
    FOR v_linea_in IN SELECT value FROM jsonb_array_elements(COALESCE(p_datos->'lineas', '[]'::JSONB))
    LOOP
        v_cantidad := COALESCE(NULLIF(v_linea_in->>'cantidad', '')::NUMERIC, 0);
        v_devolver_balon := COALESCE((v_linea_in->>'devolverBalon')::BOOLEAN, FALSE);
        v_gar_linea := fin_redondear_monto(COALESCE(NULLIF(v_linea_in->>'montoGarantia', '')::NUMERIC, 0));
        IF v_gar_linea < 0 THEN
            RETURN json_build_object('error', 'La garantía a devolver no puede ser negativa', 'registro', NULL);
        END IF;
        IF v_gar_linea > 0 AND NOT v_devolver_balon THEN
            RETURN json_build_object('error', 'La garantía solo se devuelve junto con su balón: marca el balón que regresa', 'registro', NULL);
        END IF;
        IF v_cantidad = 0 AND NOT v_devolver_balon THEN
            CONTINUE;
        END IF;

        SELECT l.value INTO v_linea
        FROM json_array_elements(v_info->'registro'->'lineas') AS l(value)
        WHERE (l.value->>'idComprobanteDetalle')::INTEGER = NULLIF(v_linea_in->>'idComprobanteDetalle', '')::INTEGER;

        IF v_linea IS NULL THEN
            RETURN json_build_object('error', format('La línea %s no pertenece al comprobante', v_linea_in->>'idComprobanteDetalle'), 'registro', NULL);
        END IF;
        IF v_lineas_validas @> jsonb_build_array(jsonb_build_object('idComprobanteDetalle', (v_linea->>'idComprobanteDetalle')::INTEGER)) THEN
            RETURN json_build_object('error', format('La línea de %s está repetida', v_linea->>'descripcion'), 'registro', NULL);
        END IF;
        IF v_cantidad < 0 THEN
            RETURN json_build_object('error', format('La cantidad de %s no puede ser negativa', v_linea->>'descripcion'), 'registro', NULL);
        END IF;
        IF v_cantidad > (v_linea->>'cantidadMax')::NUMERIC THEN
            RETURN json_build_object('error', format('La cantidad de %s no puede superar %s', v_linea->>'descripcion', (v_linea->>'cantidadMax')::NUMERIC), 'registro', NULL);
        END IF;
        IF v_devolver_balon AND NOT COALESCE((v_linea->>'puedeDevolverBalon')::BOOLEAN, FALSE) THEN
            RETURN json_build_object('error', format('El balón %s no se puede devolver (%s)',
                COALESCE(v_linea->>'codigoBalon', '?'), COALESCE(v_linea->>'situacionBalon', 'sin balón')), 'registro', NULL);
        END IF;

        IF v_gar_linea > 0 AND json_typeof(v_linea->'garantia') IS DISTINCT FROM 'object' THEN
            RETURN json_build_object('error', format('El balón %s no tiene garantía por devolver', COALESCE(v_linea->>'codigoBalon', '?')), 'registro', NULL);
        END IF;
        IF v_gar_linea > (v_linea->'garantia'->>'saldo')::NUMERIC THEN
            RETURN json_build_object('error', format('La garantía del balón %s no puede superar S/ %s',
                COALESCE(v_linea->>'codigoBalon', '?'), to_char((v_linea->'garantia'->>'saldo')::NUMERIC, 'FM999999990.00')), 'registro', NULL);
        END IF;
        v_garantia_total := v_garantia_total + v_gar_linea;

        v_lineas_validas := v_lineas_validas || jsonb_build_array(
            (v_linea::JSONB) || jsonb_build_object('cantidad', v_cantidad, 'devolverBalon', v_devolver_balon, 'montoGarantia', v_gar_linea)
        );
    END LOOP;

    -- El gas solo vuelve dentro de un balón: si regresa gas de un producto, al menos uno
    -- de sus balones de esta venta debe volver en la misma devolución.
    SELECT g.value->>'descripcion' INTO v_err
    FROM jsonb_array_elements(v_lineas_validas) g
    WHERE NULLIF(g.value->>'idBalon', '') IS NOT NULL
      AND (g.value->>'cantidad')::NUMERIC > 0
      AND NOT EXISTS (
          SELECT 1 FROM jsonb_array_elements(v_lineas_validas) b
          WHERE b.value->>'idProducto' = g.value->>'idProducto'
            AND (b.value->>'devolverBalon')::BOOLEAN
      )
    LIMIT 1;
    IF v_err IS NOT NULL THEN
        RETURN json_build_object(
            'error', format('Para devolver gas de %s marca al menos un balón en el que regresa', v_err),
            'registro', NULL
        );
    END IF;

    -- Venta a crédito: el valor de lo que regresa se descuenta primero de la cuenta por
    -- cobrar (hasta su saldo). El dinero para el cliente nunca supera lo que pagó:
    -- lo que aún debe no se le devuelve. monto = deuda descontada + dinero entregado.
    v_saldo := COALESCE((v_comp->>'saldoPendiente')::NUMERIC, 0);
    v_aplicado := LEAST(v_saldo, COALESCE((
        SELECT ROUND(SUM((l.value->>'cantidad')::NUMERIC * COALESCE((l.value->>'precioUnitario')::NUMERIC, 0)), 2)
        FROM jsonb_array_elements(v_lineas_validas) l
    ), 0));
    v_reembolso := v_monto;

    IF jsonb_array_length(v_lineas_validas) = 0 AND v_monto <= 0 AND v_aplicado <= 0 THEN
        RETURN json_build_object('error', 'Indica al menos un ítem o un monto de devolución', 'registro', NULL);
    END IF;
    IF v_monto < 0 THEN
        RETURN json_build_object('error', 'El monto no puede ser negativo', 'registro', NULL);
    END IF;
    IF v_monto > GREATEST((v_comp->>'montoDevolvibleMax')::NUMERIC - v_saldo, 0) THEN
        RETURN json_build_object('error', CASE WHEN v_saldo > 0
            THEN format('El dinero para el cliente no puede superar S/ %s: lo que aún debe de la venta (S/ %s) no se le devuelve',
                to_char(GREATEST((v_comp->>'montoDevolvibleMax')::NUMERIC - v_saldo, 0), 'FM999999990.00'), to_char(v_saldo, 'FM999999990.00'))
            ELSE format('El monto no puede superar S/ %s', to_char((v_comp->>'montoDevolvibleMax')::NUMERIC, 'FM999999990.00')) END, 'registro', NULL);
    END IF;
    IF jsonb_array_length(v_lineas_validas) > 0 AND v_id_almacen IS NULL THEN
        RETURN json_build_object('error', 'Indica el almacén donde reingresa la mercadería', 'registro', NULL);
    END IF;

    IF v_reembolso > 0 OR v_garantia_total > 0 THEN
        IF v_id_medio IS NULL THEN
            RETURN json_build_object('error', 'Elige el medio de pago del reembolso', 'registro', NULL);
        END IF;
        v_err := fin_validar_cuenta_medio_pago(v_id_medio, v_id_cuenta_bancaria);
        IF v_err IS NOT NULL THEN
            RETURN json_build_object('error', v_err, 'registro', NULL);
        END IF;
        v_es_efectivo := fin_medio_pago_flag(v_id_medio, 'ES_EFECTIVO');
        -- La devolución de una garantía siempre va en una caja abierta (como en Garantías).
        IF v_garantia_total > 0 THEN
            v_err := fin_caja_assert_abierta(v_fecha, v_id_sucursal);
            IF v_err IS NOT NULL THEN
                RETURN json_build_object('error', format('Para devolver la garantía debe haber una caja abierta en la sucursal. %s', v_err), 'registro', NULL);
            END IF;
        END IF;
        IF v_reembolso > 0 AND v_es_efectivo THEN
            v_err := fin_caja_assert_abierta(v_fecha, v_id_sucursal);
            IF v_err IS NOT NULL THEN
                RETURN json_build_object('error', format('Para devolver en efectivo debe haber una caja abierta en la sucursal. %s', v_err), 'registro', NULL);
            END IF;
        END IF;
    ELSE
        v_id_medio := NULL;
        v_id_cuenta_bancaria := NULL;
        v_numero_operacion := NULL;
    END IF;

    SELECT lo.id INTO v_id_estado_devuelto
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoPrestamoDetalle' AND lo.nombre = 'DEVUELTO' AND lo.estado = 1 LIMIT 1;
    SELECT lo.id INTO v_id_estado_finalizado
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoAlquiler' AND lo.nombre = 'FINALIZADO' AND lo.estado = 1 LIMIT 1;

    BEGIN
        v_codigo := 'DEV-' || lpad(nextval('public.ven_devolucion_codigo_seq')::TEXT, 6, '0');
        v_glosa := LEFT(format('Devolución %s (%s)', v_codigo, v_ref_comp), 300);

        INSERT INTO ven_devolucion (
            codigo, id_comprobante, id_cliente, id_sucursal, id_almacen, fecha,
            monto, monto_aplicado_deuda, monto_reembolso, monto_garantia, id_medio_pago, id_cuenta_bancaria,
            numero_operacion, id_motivo, observacion, estado, id_usuario_creacion, id_usuario_modificacion
        ) VALUES (
            v_codigo, v_id_comprobante, v_id_cliente, v_id_sucursal, v_id_almacen, v_fecha,
            v_monto + v_aplicado, v_aplicado, v_reembolso, v_garantia_total, v_id_medio, v_id_cuenta_bancaria,
            v_numero_operacion, v_id_motivo, LEFT(v_observacion, 500), 1, p_id_usuario, p_id_usuario
        )
        RETURNING id INTO v_id;

        FOR v_linea_in IN SELECT value FROM jsonb_array_elements(v_lineas_validas)
        LOOP
            v_cantidad := (v_linea_in->>'cantidad')::NUMERIC;
            v_devolver_balon := (v_linea_in->>'devolverBalon')::BOOLEAN;
            v_reversion := NULL;

            INSERT INTO ven_devolucion_detalle (
                id_devolucion, id_comprobante_detalle, id_producto, id_balon, devolver_balon,
                cantidad, precio_unitario, importe, situacion_balon, estado,
                id_usuario_creacion, id_usuario_modificacion
            ) VALUES (
                v_id,
                (v_linea_in->>'idComprobanteDetalle')::INTEGER,
                (v_linea_in->>'idProducto')::INTEGER,
                NULLIF(v_linea_in->>'idBalon', '')::INTEGER,
                v_devolver_balon,
                v_cantidad,
                COALESCE((v_linea_in->>'precioUnitario')::NUMERIC, 0),
                ROUND(v_cantidad * COALESCE((v_linea_in->>'precioUnitario')::NUMERIC, 0), 4),
                CASE WHEN v_devolver_balon THEN v_linea_in->>'situacionBalon' END,
                1, p_id_usuario, p_id_usuario
            )
            RETURNING id INTO v_id_det;

            -- Producto o gas que regresa al stock.
            IF v_cantidad > 0
               AND ven_producto_mueve_kardex_venta((v_linea_in->>'idProducto')::INTEGER, v_linea_in->>'descripcion')
            THEN
                v_r := inv_registrar_movimiento(
                    p_naturaleza => 'PRODUCTO',
                    p_codigo_tipo_movimiento => 'INGRESO',
                    p_fecha => LOCALTIMESTAMP,
                    p_id_producto => (v_linea_in->>'idProducto')::INTEGER,
                    p_cantidad => v_cantidad,
                    p_id_almacen_origen => v_id_almacen,
                    p_codigo_tipo_documento_origen => 'DEVOLUCION_VENTA',
                    p_id_documento_origen => v_id,
                    p_id_documento_detalle => v_id_det,
                    p_glosa => v_glosa,
                    p_id_usuario_auditoria => p_id_usuario
                );
                PERFORM ven_raise_si_error(v_r);
            END IF;

            IF v_devolver_balon THEN
                SELECT b.id, b.id_estado_balon, b.id_almacen, b.id_cliente_ubicacion
                INTO v_balon
                FROM bal_balon b WHERE b.id = (v_linea_in->>'idBalon')::INTEGER
                FOR UPDATE;

                IF v_linea_in->>'situacionBalon' = 'VENDIDO' THEN
                    v_reversion := jsonb_build_object(
                        'tipo', 'VENDIDO',
                        'idEstadoBalon', v_balon.id_estado_balon,
                        'idAlmacen', v_balon.id_almacen,
                        'idClienteUbicacion', v_balon.id_cliente_ubicacion,
                        'idBaja', (
                            SELECT bb.id FROM bal_baja_balon bb
                            JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja AND mb.nombre = 'VENDIDO'
                            WHERE bb.estado = 1 AND bb.estado_aprobacion = 'APROBADA'
                              AND bb.id_balon = v_balon.id AND bb.id_comprobante_venta = v_id_comprobante
                            ORDER BY bb.id DESC LIMIT 1
                        )
                    );
                    v_r := bal_restaurar_balon(v_balon.id, p_id_usuario, v_glosa, v_id_almacen);
                    PERFORM ven_raise_si_error(v_r);
                ELSIF v_linea_in->>'situacionBalon' = 'PRESTAMO' THEN
                    SELECT jsonb_build_object(
                        'tipo', 'PRESTAMO',
                        'idPrestamoDetalle', pd.id,
                        'idEstadoDetalle', pd.id_estado,
                        'idPrestamo', p.id,
                        'idEstadoPrestamo', p.id_estado,
                        'fechaRetornoReal', p.fecha_retorno_real
                    )
                    INTO v_reversion
                    FROM bal_prestamo p
                    JOIN bal_prestamo_detalle pd ON pd.id_prestamo = p.id AND pd.estado = 1
                    WHERE p.estado = 1 AND p.id_comprobante_venta = v_id_comprobante
                      AND pd.id_balon = v_balon.id AND pd.fecha_devolucion IS NULL
                    ORDER BY pd.id DESC LIMIT 1
                    FOR UPDATE OF pd;
                ELSIF v_linea_in->>'situacionBalon' = 'ALQUILER' THEN
                    SELECT jsonb_build_object(
                        'tipo', 'ALQUILER',
                        'idAlquiler', al.id,
                        'idEstadoAlquiler', al.id_estado,
                        'fechaFinReal', al.fecha_fin_real
                    )
                    INTO v_reversion
                    FROM bal_alquiler al
                    WHERE al.estado = 1 AND al.id_comprobante_venta = v_id_comprobante
                    ORDER BY al.id DESC LIMIT 1
                    FOR UPDATE;
                END IF;

                v_r := inv_registrar_movimiento(
                    p_naturaleza => 'BALON',
                    p_codigo_tipo_movimiento => 'ENTRADA_DEVOLUCION',
                    p_fecha => LOCALTIMESTAMP,
                    p_id_balon => v_balon.id,
                    p_cantidad => 1,
                    p_id_almacen_destino => v_id_almacen,
                    p_id_cliente => v_id_cliente,
                    p_codigo_tipo_documento_origen => 'DEVOLUCION_VENTA',
                    p_id_documento_origen => v_id,
                    p_id_documento_detalle => v_id_det,
                    p_glosa => v_glosa,
                    p_id_usuario_auditoria => p_id_usuario,
                    p_forzar => TRUE
                );
                PERFORM ven_raise_si_error(v_r);

                IF v_reversion->>'tipo' = 'PRESTAMO' THEN
                    UPDATE bal_prestamo_detalle
                    SET fecha_devolucion = v_fecha,
                        id_estado = COALESCE(v_id_estado_devuelto, id_estado),
                        observacion = LEFT(CONCAT_WS(' | ', NULLIF(TRIM(observacion), ''), v_glosa), 500),
                        id_usuario_modificacion = p_id_usuario,
                        fecha_modificacion = NOW()
                    WHERE id = (v_reversion->>'idPrestamoDetalle')::INTEGER;
                    PERFORM bal_prestamo_cerrar_si_completo((v_reversion->>'idPrestamo')::INTEGER, v_fecha, p_id_usuario);

                    -- Garantía del balón: se devuelve con el medio de la devolución.
                    IF (v_linea_in->>'montoGarantia')::NUMERIC > 0 THEN
                        v_id_garantia := (v_linea_in->'garantia'->>'id')::INTEGER;
                        v_r := ven_devolver_garantia(
                            v_id_garantia, (v_linea_in->>'montoGarantia')::NUMERIC, v_id_comprobante, v_fecha,
                            NULL, p_id_usuario, v_id_medio, v_id_cuenta_bancaria, v_numero_operacion
                        );
                        PERFORM ven_raise_si_error(v_r);
                        SELECT MAX(gm.id) INTO v_id_mov_garantia
                        FROM ven_garantia_movimiento gm
                        WHERE gm.id_garantia = v_id_garantia AND gm.estado = 1;
                        UPDATE ven_garantia_movimiento
                        SET observacion = LEFT('Devolución de garantía por ' || v_glosa, 500)
                        WHERE id = v_id_mov_garantia;
                        v_reversion := v_reversion || jsonb_build_object('garantia', jsonb_build_object(
                            'idGarantia', v_id_garantia,
                            'idMovimiento', v_id_mov_garantia,
                            'monto', (v_linea_in->>'montoGarantia')::NUMERIC
                        ));
                    END IF;
                ELSIF v_reversion->>'tipo' = 'ALQUILER' THEN
                    UPDATE bal_alquiler
                    SET fecha_fin_real = COALESCE(fecha_fin_real, v_fecha),
                        id_estado = COALESCE(v_id_estado_finalizado, id_estado),
                        id_usuario_modificacion = p_id_usuario,
                        fecha_modificacion = NOW()
                    WHERE id = (v_reversion->>'idAlquiler')::INTEGER;
                END IF;

                UPDATE ven_devolucion_detalle SET datos_reversion = v_reversion WHERE id = v_id_det;
            END IF;
        END LOOP;

        IF v_reembolso > 0 AND v_es_efectivo THEN
            v_r := fin_crear_caja_gasto(
                v_fecha,
                LEFT(v_glosa, 200),
                v_reembolso,
                v_id_medio,
                (SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
                  WHERE l.nombre = 'CategoriaGasto' AND lo.nombre = 'DEVOLUCION_CLIENTE' AND lo.estado = 1 LIMIT 1),
                v_numero_operacion,
                v_observacion,
                NULL,
                p_id_usuario,
                v_id_sucursal,
                v_id_cuenta_bancaria
            );
            PERFORM ven_raise_si_error(v_r);
            UPDATE ven_devolucion SET id_caja_gasto = (v_r->'registro'->>'id')::INTEGER WHERE id = v_id;
        ELSIF v_reembolso > 0 THEN
            -- Yape, transferencia, etc.: también es gasto de la devolución, pero no exige caja
            -- abierta (como los cobros sin efectivo). Va en la sesión de su fecha si existe y,
            -- si esa caja ya cerró, se recalcula su arqueo.
            INSERT INTO fin_caja_gasto (
                id_sesion, fecha, concepto, monto, id_medio_pago, id_categoria_gasto,
                numero_operacion, observacion, id_cuenta_bancaria, id_usuario_creacion
            ) VALUES (
                (SELECT s.id FROM fin_caja_sesion s
                  WHERE s.estado = 1 AND s.fecha = v_fecha
                    AND COALESCE(s.id_sucursal, 0) = COALESCE(v_id_sucursal, 0)
                  ORDER BY s.id DESC LIMIT 1),
                v_fecha, LEFT(v_glosa, 200), v_reembolso, v_id_medio,
                (SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
                  WHERE l.nombre = 'CategoriaGasto' AND lo.nombre = 'DEVOLUCION_CLIENTE' AND lo.estado = 1 LIMIT 1),
                NULLIF(TRIM(v_numero_operacion), ''), NULLIF(TRIM(v_observacion), ''),
                v_id_cuenta_bancaria, p_id_usuario
            )
            RETURNING id INTO v_id_gasto;
            UPDATE ven_devolucion SET id_caja_gasto = v_id_gasto WHERE id = v_id;
            PERFORM fin_caja_refrescar_cerrada(
                v_fecha, v_id_sucursal, v_reembolso,
                'Se registró el reembolso de la devolución ' || v_codigo, p_id_usuario
            );
        END IF;

        -- Descuenta de la cuenta por cobrar el valor de lo que regresa, con el motivo
        -- (abono AJUSTE_DEVOLUCION, no mueve caja).
        IF v_aplicado > 0 AND fin_cancelar_cuenta_por_devolucion(
            v_id_comprobante,
            v_aplicado,
            v_codigo,
            COALESCE(
                (SELECT COALESCE(NULLIF(TRIM(lo.descripcion), ''), lo.nombre) FROM gen_lista_opciones lo WHERE lo.id = v_id_motivo),
                NULLIF(TRIM(v_observacion), '')
            ),
            v_fecha,
            p_id_usuario
        ) <> v_aplicado THEN
            RAISE EXCEPTION 'El saldo de la cuenta por cobrar cambió mientras se registraba: vuelve a intentarlo';
        END IF;
    EXCEPTION WHEN raise_exception THEN
        RETURN json_build_object('error', SQLERRM, 'registro', NULL);
    END;

    RETURN ven_obtener_devolucion(v_id);
END;
$function$;
