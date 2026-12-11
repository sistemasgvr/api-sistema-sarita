-- Corrección de datos: cilindros vendidos y ya entregados cuya baja comercial quedó PENDIENTE.
--   baja 5 | GA785012   (id 27)  | F002-00000154 | reparto 366 REALIZADA | cliente 374
--   baja 6 | U388694    (id 491) | B002-00000098 | reparto 482 REALIZADA | cliente 398
--   baja 7 | 121Y320102 (id 559) | B002-00000108 | reparto 644 REALIZADA | cliente 425
-- Qué pasó: el reparto se culminó antes de que age_culminar_entrega aprobara la baja (migración 20261207).
--   Desde esa migración la baja ya no aparece en la bandeja ni se puede aprobar a mano.
-- Qué hace: aprueba las 3 bajas con bal_aprobar_baja_balon, igual que lo haría hoy la entrega:
--   * el cilindro pasa de EN_PODER_CLIENTE a DADO_DE_BAJA;
--   * se registra su SALIDA_VENTA en el kardex (hoy no existe), con la fecha en que se culminó el reparto.
-- Ojo con 121Y320102: hoy figura ubicado en el cliente 188 (CLINICA FLORIAN), dato anterior a la venta.
--   Boleta, orden de salida y reparto son del cliente 425; queda ubicado en el 425.
-- Auditoría: queda a nombre del usuario 4 (culminó los 3 repartos), con 'regularizada' en la observación.
-- No toca stock de gas ni de productos, comprobantes, cuentas ni caja.
-- Seguro: si algo ya no está EXACTAMENTE como se diagnosticó, aborta sin cambiar nada (repetirlo también aborta).
-- REQUIERE la migración 20261207 (bal_aprobar_baja_balon con p_omitir_permiso).
BEGIN;

SET LOCAL lock_timeout = '5s';

DO $$
DECLARE
    v_caso RECORD;
    v_res JSON;
    v_id_mov INTEGER;
    v_cierre TIMESTAMP;
    v_n INTEGER := 0;
BEGIN
    FOR v_caso IN
        SELECT *
        FROM (VALUES
            (5,  27, 'GA785012',   334, 374, 374, 366),
            (6, 491, 'U388694',    414, 398, 398, 482),
            (7, 559, '121Y320102', 548, 425, 188, 644)
        ) AS t(id_baja, id_balon, codigo, id_venta, id_cliente, id_cliente_ubicacion, id_actividad)
    LOOP
        -- ── Verificaciones: el estado actual debe ser el que se diagnosticó ──
        PERFORM 1
        FROM bal_baja_balon bb
        JOIN bal_balon b ON b.id = bb.id_balon
        JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja
        JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
        WHERE bb.id = v_caso.id_baja
          AND bb.estado = 1
          AND bb.estado_aprobacion = 'PENDIENTE'
          AND bb.id_movimiento IS NULL
          AND bb.id_comprobante_venta = v_caso.id_venta
          AND bb.id_cliente_comprador = v_caso.id_cliente
          AND mb.nombre = 'VENDIDO'
          AND b.id = v_caso.id_balon
          AND b.codigo_balon = v_caso.codigo
          AND b.estado = 1
          AND b.id_almacen IS NULL
          AND b.id_cliente_ubicacion = v_caso.id_cliente_ubicacion
          AND eb.nombre = 'EN_PODER_CLIENTE'
        FOR UPDATE OF bb, b;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'ABORTA: la baja % o el cilindro % ya no están como se diagnosticó', v_caso.id_baja, v_caso.codigo;
        END IF;

        IF NOT EXISTS (
            SELECT 1 FROM ven_comprobante c
            WHERE c.id = v_caso.id_venta AND c.estado = 1 AND c.id_cliente = v_caso.id_cliente
        ) THEN
            RAISE EXCEPTION 'ABORTA: la venta % del cilindro % fue anulada o cambió de cliente', v_caso.id_venta, v_caso.codigo;
        END IF;

        SELECT a.fecha_hora_cierre INTO v_cierre
        FROM age_actividad a
        JOIN doc_salida ds ON ds.id = a.id_doc_salida AND ds.estado = 1
        JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
        WHERE a.id = v_caso.id_actividad
          AND a.estado = 1
          AND ea.nombre = 'REALIZADA'
          AND ds.id_venta = v_caso.id_venta;
        IF v_cierre IS NULL THEN
            RAISE EXCEPTION 'ABORTA: el reparto % del cilindro % ya no figura REALIZADA', v_caso.id_actividad, v_caso.codigo;
        END IF;

        IF EXISTS (SELECT 1 FROM inv_movimiento m WHERE m.id_balon = v_caso.id_balon AND m.estado = 1) THEN
            RAISE EXCEPTION 'ABORTA: el cilindro % ya tiene movimientos de kardex; revisar a mano', v_caso.codigo;
        END IF;

        -- ── Corrección ──
        UPDATE bal_baja_balon
        SET observacion = 'Venta de cilindro desde POS (baja regularizada: ya entregado)'
        WHERE id = v_caso.id_baja;

        v_res := bal_aprobar_baja_balon(v_caso.id_baja, 4, 4, TRUE);
        IF v_res->>'error' IS NOT NULL THEN
            RAISE EXCEPTION 'ABORTA: baja % (%): %', v_caso.id_baja, v_caso.codigo, v_res->>'error';
        END IF;

        SELECT bb.id_movimiento INTO v_id_mov FROM bal_baja_balon bb WHERE bb.id = v_caso.id_baja;

        -- El kardex refleja el día de la entrega, no el de esta corrección.
        UPDATE inv_movimiento SET fecha = v_cierre WHERE id = v_id_mov;

        -- ── Comprobación del resultado ──
        IF NOT EXISTS (
            SELECT 1
            FROM bal_baja_balon bb
            JOIN bal_balon b ON b.id = bb.id_balon
            JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
            JOIN inv_movimiento m ON m.id = bb.id_movimiento AND m.estado = 1
            WHERE bb.id = v_caso.id_baja
              AND bb.estado_aprobacion = 'APROBADA'
              AND eb.nombre = 'DADO_DE_BAJA'
              AND b.id_cliente_ubicacion = v_caso.id_cliente
              AND m.id_balon = v_caso.id_balon
              AND m.id_documento_origen = v_caso.id_venta
              AND m.fecha = v_cierre
        ) THEN
            RAISE EXCEPTION 'ABORTA: el resultado de la baja % (%) no es el esperado', v_caso.id_baja, v_caso.codigo;
        END IF;

        v_n := v_n + 1;
        RAISE NOTICE 'Baja % aprobada: cilindro %, movimiento %, fecha %', v_caso.id_baja, v_caso.codigo, v_id_mov, v_cierre;
    END LOOP;

    RAISE NOTICE 'Bajas regularizadas: %', v_n;
END $$;

COMMIT;
