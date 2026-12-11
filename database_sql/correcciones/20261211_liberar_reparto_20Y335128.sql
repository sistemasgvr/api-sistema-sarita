-- Corrección de datos: cilindro 20Y335128 (id 435), vendido en B002-00000210 (venta 766, cliente 459).
-- Qué pasó: la venta se emitió el 07/12 antes de la migración 20261207, así que la baja comercial (baja 9)
--   se aprobó al emitir y el cilindro quedó DADO_DE_BAJA. El reparto OS-01-2026-000387 (actividad 767)
--   exige que el cilindro esté en PENDIENTE_ENVIO, por lo que no se puede iniciar ni culminar.
-- Qué hace: deja el cilindro y la baja como los deja hoy una venta aún no entregada:
--   * cilindro: PENDIENTE_ENVIO, en el almacén 2, sin cliente de ubicación;
--   * baja 9: PENDIENTE (la aprueba sola la entrega al culminar el reparto);
--   * movimiento 2629 (SALIDA_VENTA del 07/12): anulado; al culminar se registra el real con su fecha;
--   * historial: se conserva y se agrega un evento REACTIVACION que explica el cambio.
-- No toca stock de gas ni de productos, comprobante, cuentas ni caja. Reemplaza, para este caso, al bloque
-- "2) Reparación de datos" de la migración 20261207.
-- Seguro: si algo ya no está EXACTAMENTE como se diagnosticó, aborta sin cambiar nada (repetirlo también aborta).
-- REQUIERE las funciones de la migración 20261207 ya cargadas.
BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL TIME ZONE 'America/Lima';

DO $$
DECLARE
    v_pend_envio INTEGER;
    v_baja_estado INTEGER;
    v_motivo INTEGER;
BEGIN
    SELECT lo.id INTO v_pend_envio FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND lo.nombre = 'PENDIENTE_ENVIO' AND lo.estado = 1 LIMIT 1;
    SELECT lo.id INTO v_baja_estado FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND lo.nombre = 'DADO_DE_BAJA' AND lo.estado = 1 LIMIT 1;
    IF v_pend_envio IS NULL OR v_baja_estado IS NULL THEN
        RAISE EXCEPTION 'ABORTA: faltan estados en el catálogo EstadoBalon';
    END IF;

    -- ── Verificaciones: el estado actual debe ser el que se diagnosticó ──
    IF to_regprocedure('public.bal_aprobar_baja_balon(integer,integer,integer,boolean)') IS NULL THEN
        RAISE EXCEPTION 'ABORTA: faltan las funciones de la migración 20261207';
    END IF;

    PERFORM 1 FROM bal_balon
    WHERE id = 435 AND codigo_balon = '20Y335128' AND estado = 1
      AND id_estado_balon = v_baja_estado AND id_almacen IS NULL AND id_cliente_ubicacion = 459
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'ABORTA: el cilindro 20Y335128 ya no está DADO_DE_BAJA con el cliente 459';
    END IF;

    SELECT id_motivo_baja INTO v_motivo FROM bal_baja_balon
    WHERE id = 9 AND id_balon = 435 AND estado = 1 AND estado_aprobacion = 'APROBADA'
      AND id_comprobante_venta = 766 AND id_movimiento = 2629
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'ABORTA: la baja 9 ya no está como se diagnosticó';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM ven_comprobante WHERE id = 766 AND estado = 1 AND id_cliente = 459 AND id_almacen = 2) THEN
        RAISE EXCEPTION 'ABORTA: la venta B002-00000210 fue anulada o cambió';
    END IF;

    PERFORM 1 FROM age_actividad a
    JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
    JOIN doc_salida ds ON ds.id = a.id_doc_salida AND ds.estado = 1
    JOIN gen_lista_opciones ec ON ec.id = ds.id_estado_ciclo
    WHERE a.id = 767 AND a.estado = 1 AND ea.nombre = 'PENDIENTE'
      AND ds.id = 387 AND ds.id_venta = 766 AND ec.nombre <> 'ANULADA'
    FOR UPDATE OF a;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'ABORTA: el reparto 767 ya no está PENDIENTE o su orden de salida cambió';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM inv_movimiento WHERE id = 2629 AND id_balon = 435 AND estado = 1 AND id_producto IS NULL AND id_almacen_anterior = 2) THEN
        RAISE EXCEPTION 'ABORTA: el movimiento 2629 ya no está vigente o cambió';
    END IF;
    IF EXISTS (SELECT 1 FROM inv_movimiento WHERE id_balon = 435 AND estado = 1 AND id > 2629) THEN
        RAISE EXCEPTION 'ABORTA: el cilindro 20Y335128 tiene movimientos posteriores; revisar a mano';
    END IF;

    -- ── Corrección ──
    UPDATE inv_movimiento SET estado = 0, fecha_modificacion = NOW() WHERE id = 2629;

    UPDATE bal_baja_balon
    SET estado_aprobacion = 'PENDIENTE',
        id_usuario_autoriza = NULL,
        fecha_autorizacion = NULL,
        id_movimiento = NULL,
        fecha_modificacion = NOW()
    WHERE id = 9;

    UPDATE bal_balon
    SET id_estado_balon = v_pend_envio,
        id_almacen = 2,
        id_cliente_ubicacion = NULL,
        fecha_modificacion = NOW()
    WHERE id = 435;

    PERFORM bal_registrar_estado_historial(
        435, 'REACTIVACION', 9, v_motivo, v_baja_estado, v_pend_envio,
        'Baja por venta revertida: B002-00000210 aún sin entregar', NULL, NOW()
    );

    RAISE NOTICE 'Cilindro 20Y335128 liberado a PENDIENTE_ENVIO; baja 9 PENDIENTE; movimiento 2629 anulado';
END $$;

COMMIT;
