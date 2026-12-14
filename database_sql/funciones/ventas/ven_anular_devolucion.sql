-- Anula una devolución: revierte inventario y balones, restaura préstamo/alquiler/baja,
-- vuelve a dejar pendiente la cuenta por cobrar que canceló
-- anula el gasto del reembolso (solo en efectivo la caja del gasto debe seguir abierta)
-- y deshace la devolución de garantía que hizo (la garantía recupera su saldo).
DROP FUNCTION IF EXISTS public.ven_anular_devolucion (p_id integer, p_motivo character varying, p_id_usuario integer);

CREATE OR REPLACE FUNCTION public.ven_anular_devolucion (
  p_id integer,
  p_motivo character varying,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_dev RECORD;
    v_det RECORD;
    v_estado_caja VARCHAR;
    v_gasto_efectivo BOOLEAN := FALSE;
    v_gasto fin_caja_gasto%ROWTYPE;
    v_codigo_usado VARCHAR;
    v_r JSON;
    v_rev JSONB;
    v_pago RECORD;
    v_mov RECORD;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF NULLIF(TRIM(p_motivo), '') IS NULL THEN
        RETURN json_build_object('error', 'Indica el motivo de la anulación', 'registro', NULL);
    END IF;

    SELECT * INTO v_dev FROM ven_devolucion WHERE id = p_id FOR UPDATE;
    IF NOT FOUND OR v_dev.estado <> 1 THEN
        RETURN json_build_object('error', 'La devolución no existe o ya fue anulada', 'registro', NULL);
    END IF;

    -- Un balón devuelto que ya se movió en otra operación no se puede regresar al cliente.
    SELECT b.codigo_balon INTO v_codigo_usado
    FROM ven_devolucion_detalle dd
    JOIN bal_balon b ON b.id = dd.id_balon
    WHERE dd.id_devolucion = p_id AND dd.estado = 1 AND dd.devolver_balon
      AND EXISTS (
          SELECT 1 FROM inv_movimiento m
          WHERE m.estado = 1 AND m.naturaleza = 'BALON' AND m.id_balon = dd.id_balon
            AND m.id > (
                SELECT COALESCE(MAX(md.id), 0) FROM inv_movimiento md
                WHERE md.estado = 1 AND md.naturaleza = 'BALON' AND md.id_balon = dd.id_balon
                  AND md.id_documento_origen = p_id
                  AND md.id_tipo_documento_origen = (
                      SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
                      WHERE l.nombre = 'TipoDocumentoRef' AND lo.nombre = 'DEVOLUCION_VENTA' LIMIT 1
                  )
            )
      )
    LIMIT 1;
    IF v_codigo_usado IS NOT NULL THEN
        RETURN json_build_object('error', format('El balón %s ya se usó en otra operación; no se puede anular', v_codigo_usado), 'registro', NULL);
    END IF;

    SELECT * INTO v_gasto FROM fin_caja_gasto WHERE id = v_dev.id_caja_gasto;
    v_gasto_efectivo := v_gasto.id IS NOT NULL AND fin_medio_pago_flag(v_gasto.id_medio_pago, 'ES_EFECTIVO');

    -- Solo el reembolso en efectivo exige que su caja siga abierta.
    IF v_gasto_efectivo THEN
        SELECT UPPER(est.nombre) INTO v_estado_caja
        FROM fin_caja_gasto g
        JOIN fin_caja_sesion s ON s.id = g.id_sesion AND s.estado = 1
        JOIN gen_lista_opciones est ON est.id = s.id_estado
        WHERE g.id = v_dev.id_caja_gasto;
        IF v_estado_caja IS DISTINCT FROM 'ABIERTA' THEN
            RETURN json_build_object(
                'error', 'La caja donde se pagó el reembolso en efectivo ya cerró; para anular la devolución la caja debe estar abierta',
                'registro', NULL
            );
        END IF;
    END IF;

    -- La garantía devuelta en efectivo exige que la caja de ese día siga abierta.
    SELECT gm.fecha INTO v_mov
    FROM ven_devolucion_detalle dd
    JOIN ven_garantia_movimiento gm ON gm.id = (dd.datos_reversion->'garantia'->>'idMovimiento')::INTEGER AND gm.estado = 1
    WHERE dd.id_devolucion = p_id AND dd.estado = 1
      AND fin_medio_pago_flag(gm.id_medio_pago, 'ES_EFECTIVO')
      AND fin_caja_assert_abierta(gm.fecha, gm.id_sucursal) IS NOT NULL
    LIMIT 1;
    IF FOUND THEN
        RETURN json_build_object(
            'error', 'La caja donde se devolvió la garantía en efectivo ya cerró; para anular la devolución la caja debe estar abierta',
            'registro', NULL
        );
    END IF;

    BEGIN
        v_r := inv_revertir_por_documento('DEVOLUCION_VENTA', p_id, p_id_usuario);
        PERFORM ven_raise_si_error(v_r);

        FOR v_det IN
            SELECT dd.id, dd.id_balon, dd.datos_reversion
            FROM ven_devolucion_detalle dd
            WHERE dd.id_devolucion = p_id AND dd.estado = 1 AND dd.devolver_balon AND dd.datos_reversion IS NOT NULL
        LOOP
            v_rev := v_det.datos_reversion;
            IF v_rev->>'tipo' = 'PRESTAMO' THEN
                UPDATE bal_prestamo_detalle
                SET fecha_devolucion = NULL,
                    id_estado = NULLIF(v_rev->>'idEstadoDetalle', '')::INTEGER,
                    id_usuario_modificacion = p_id_usuario,
                    fecha_modificacion = NOW()
                WHERE id = (v_rev->>'idPrestamoDetalle')::INTEGER;
                UPDATE bal_prestamo
                SET id_estado = NULLIF(v_rev->>'idEstadoPrestamo', '')::INTEGER,
                    fecha_retorno_real = NULLIF(v_rev->>'fechaRetornoReal', '')::DATE,
                    id_usuario_modificacion = p_id_usuario,
                    fecha_modificacion = NOW()
                WHERE id = (v_rev->>'idPrestamo')::INTEGER;

                -- La garantía devuelta con este balón recupera su saldo.
                SELECT gm.* INTO v_mov
                FROM ven_garantia_movimiento gm
                WHERE gm.id = NULLIF(v_rev->'garantia'->>'idMovimiento', '')::INTEGER AND gm.estado = 1
                FOR UPDATE;
                IF FOUND THEN
                    UPDATE ven_garantia_movimiento
                    SET estado = 0, id_usuario_modificacion = p_id_usuario, fecha_modificacion = NOW()
                    WHERE id = v_mov.id;
                    UPDATE ven_garantia
                    SET monto_devuelto = GREATEST(monto_devuelto - v_mov.monto, 0),
                        monto_saldo = monto_saldo + v_mov.monto,
                        id_usuario_modificacion = p_id_usuario,
                        fecha_modificacion = NOW()
                    WHERE id = v_mov.id_garantia;
                    UPDATE ven_garantia g
                    SET id_estado = COALESCE((
                            SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
                            WHERE l.nombre = 'EstadoGarantia' AND lo.estado = 1
                              AND lo.nombre = CASE
                                  WHEN g.monto_saldo <= 0 AND g.monto_transferido > 0 THEN 'TRANSFERIDA'
                                  WHEN g.monto_saldo <= 0 THEN 'DEVUELTA'
                                  WHEN g.monto_devuelto > 0 OR g.monto_transferido > 0 THEN 'PARCIAL'
                                  ELSE 'ACTIVA'
                              END
                            LIMIT 1
                        ), g.id_estado),
                        fecha_reembolso = CASE WHEN g.monto_saldo <= 0 THEN g.fecha_reembolso END
                    WHERE g.id = v_mov.id_garantia;
                    IF NOT fin_medio_pago_flag(v_mov.id_medio_pago, 'ES_EFECTIVO') THEN
                        PERFORM fin_caja_refrescar_cerrada(
                            v_mov.fecha, v_mov.id_sucursal, v_mov.monto,
                            'Se anuló la devolución de garantía de ' || v_dev.codigo, p_id_usuario
                        );
                    END IF;
                END IF;
            ELSIF v_rev->>'tipo' = 'ALQUILER' THEN
                UPDATE bal_alquiler
                SET id_estado = NULLIF(v_rev->>'idEstadoAlquiler', '')::INTEGER,
                    fecha_fin_real = NULLIF(v_rev->>'fechaFinReal', '')::DATE,
                    id_usuario_modificacion = p_id_usuario,
                    fecha_modificacion = NOW()
                WHERE id = (v_rev->>'idAlquiler')::INTEGER;
            ELSIF v_rev->>'tipo' = 'VENDIDO' THEN
                UPDATE bal_balon
                SET id_estado_balon = (v_rev->>'idEstadoBalon')::INTEGER,
                    id_almacen = NULLIF(v_rev->>'idAlmacen', '')::INTEGER,
                    id_cliente_ubicacion = NULLIF(v_rev->>'idClienteUbicacion', '')::INTEGER,
                    id_usuario_modificacion = p_id_usuario,
                    fecha_modificacion = NOW()
                WHERE id = v_det.id_balon;
                IF NULLIF(v_rev->>'idBaja', '') IS NOT NULL THEN
                    UPDATE bal_baja_balon
                    SET estado_aprobacion = 'APROBADA',
                        id_usuario_modificacion = p_id_usuario,
                        fecha_modificacion = NOW()
                    WHERE id = (v_rev->>'idBaja')::INTEGER;
                END IF;
                PERFORM bal_registrar_estado_historial(
                    v_det.id_balon, 'BAJA_APROBADA', NULLIF(v_rev->>'idBaja', '')::INTEGER, NULL,
                    NULL, (v_rev->>'idEstadoBalon')::INTEGER,
                    LEFT(format('Anulación de la devolución %s: el cilindro vuelve a figurar como vendido', v_dev.codigo), 500),
                    p_id_usuario, NOW()
                );
            END IF;
        END LOOP;

        -- La cuenta por cobrar cancelada por esta devolución vuelve a quedar pendiente.
        FOR v_pago IN
            SELECT p.id
            FROM fin_pago p
            JOIN gen_lista_opciones mp ON mp.id = p.id_medio_pago AND mp.nombre = 'AJUSTE_DEVOLUCION'
            WHERE p.estado = 1 AND p.referencia = v_dev.codigo
        LOOP
            v_r := fin_anular_pago(v_pago.id, NULL, p_id_usuario);
            PERFORM ven_raise_si_error(v_r);
        END LOOP;

        IF v_gasto_efectivo THEN
            v_r := fin_eliminar_caja_gasto(v_dev.id_caja_gasto, p_id_usuario);
            PERFORM ven_raise_si_error(v_r);
        ELSIF v_gasto.id IS NOT NULL AND v_gasto.estado = 1 THEN
            UPDATE fin_caja_gasto
            SET estado = 0, id_usuario_modificacion = p_id_usuario, fecha_modificacion = NOW()
            WHERE id = v_gasto.id;
            PERFORM fin_caja_refrescar_cerrada(
                v_gasto.fecha,
                (SELECT s.id_sucursal FROM fin_caja_sesion s WHERE s.id = v_gasto.id_sesion),
                v_gasto.monto,
                'Se anuló el reembolso de la devolución ' || v_dev.codigo, p_id_usuario
            );
        END IF;

        UPDATE ven_devolucion
        SET estado = 0,
            motivo_anulacion = LEFT(TRIM(p_motivo), 300),
            fecha_anulacion = NOW(),
            id_usuario_anulacion = p_id_usuario,
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE id = p_id;
    EXCEPTION WHEN raise_exception THEN
        RETURN json_build_object('error', SQLERRM, 'registro', NULL);
    END;

    RETURN ven_obtener_devolucion(p_id);
END;
$function$;
