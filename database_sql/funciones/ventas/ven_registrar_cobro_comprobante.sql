-- Completa o corrige los datos de cobro (medio, cuenta, operación) de una venta ya emitida
DROP FUNCTION IF EXISTS public.ven_registrar_cobro_comprobante (
  p_id_comprobante integer,
  p_pagos json,
  p_id_usuario integer
);

CREATE OR REPLACE FUNCTION public.ven_registrar_cobro_comprobante (
  p_id_comprobante integer,
  p_pagos json DEFAULT NULL::json,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_estado VARCHAR;
    v_fecha DATE;
    v_id_sucursal INTEGER;
    v_pago JSON;
    v_id_pago INTEGER;
    v_id_medio INTEGER;
    v_id_cuenta INTEGER;
    v_cambia_medio BOOLEAN;
    v_linea RECORD;
    v_error TEXT;
    v_actualizados INTEGER := 0;
    v_medio_principal INTEGER;
    v_hubo_cambio_medio BOOLEAN := FALSE;
    v_cambios TEXT;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_pagos IS NULL OR json_typeof(p_pagos) <> 'array' THEN
        RETURN json_build_object('error', 'Los cobros deben enviarse como una lista', 'registro', NULL);
    END IF;

    -- La caja del cobro es la del día de la venta (fecha_venta), no la de emisión.
    SELECT UPPER(COALESCE(est.nombre, '')), COALESCE(c.fecha_venta, c.fecha), c.id_sucursal
    INTO v_estado, v_fecha, v_id_sucursal
    FROM ven_comprobante c
    LEFT JOIN gen_lista_opciones est ON est.id = c.id_estado
    WHERE c.id = p_id_comprobante AND c.estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('error', 'El comprobante no existe o está inactivo', 'registro', NULL);
    END IF;

    IF v_estado = 'ANULADO' THEN
        RETURN json_build_object(
            'error', 'El comprobante está anulado: no se puede registrar su cobro',
            'registro', NULL
        );
    END IF;

    -- Los errores por línea abortan con RAISE: así no queda un cambio a medias.
    FOR v_pago IN SELECT * FROM json_array_elements(p_pagos)
    LOOP
        v_id_pago := NULLIF(v_pago ->> 'idPago', '')::INTEGER;

        IF v_id_pago IS NULL THEN
            RAISE EXCEPTION '%', 'Falta el identificador de la línea de cobro';
        END IF;

        SELECT * INTO v_linea
        FROM ven_comprobante_pago
        WHERE id = v_id_pago AND id_comprobante = p_id_comprobante AND estado = 1;

        IF NOT FOUND THEN
            RAISE EXCEPTION '%', format('La línea de cobro %s no pertenece a este comprobante', v_id_pago);
        END IF;

        v_id_medio := COALESCE(NULLIF(v_pago ->> 'idMedioPago', '')::INTEGER, v_linea.id_medio_pago);
        v_cambia_medio := v_id_medio IS DISTINCT FROM v_linea.id_medio_pago;

        IF v_cambia_medio THEN
            IF fin_medio_pago_flag(v_id_medio, 'ES_CREDITO') THEN
                RAISE EXCEPTION '%', 'No se puede cambiar el cobro a crédito: la venta ya se registró como contado.';
            END IF;

            v_hubo_cambio_medio := TRUE;
            v_cambios := CONCAT_WS(', ', v_cambios, (
                SELECT CONCAT_WS(' → ',
                    COALESCE(MAX(INITCAP(REPLACE(lo.nombre, '_', ' '))) FILTER (WHERE lo.id = v_linea.id_medio_pago), 'Sin medio'),
                    MAX(INITCAP(REPLACE(lo.nombre, '_', ' '))) FILTER (WHERE lo.id = v_id_medio)
                )
                FROM gen_lista_opciones lo
                WHERE lo.id IN (v_linea.id_medio_pago, v_id_medio)
            ));

            -- Solo exige la caja abierta si entra o sale efectivo; entre medios sin efectivo
            -- (Yape, Plin, transferencia...) basta recalcular el arqueo si la caja está cerrada.
            IF v_linea.id_medio_pago IS NULL
               OR fin_medio_pago_flag(v_linea.id_medio_pago, 'ES_EFECTIVO')
               OR fin_medio_pago_flag(v_id_medio, 'ES_EFECTIVO') THEN
                v_error := fin_caja_assert_abierta(v_fecha, v_id_sucursal);
                IF v_error IS NOT NULL THEN
                    RAISE EXCEPTION '%', 'El cambio de medio de pago afecta la caja del '
                            || to_char(v_fecha, 'DD/MM/YYYY') || '. ' || v_error;
                END IF;
            END IF;

            -- Con otro medio, la cuenta anterior ya no aplica: se toma solo la enviada.
            v_id_cuenta := NULLIF(v_pago ->> 'idCuentaBancaria', '')::INTEGER;
        ELSE
            v_id_cuenta := COALESCE(
                NULLIF(v_pago ->> 'idCuentaBancaria', '')::INTEGER,
                v_linea.id_cuenta_bancaria
            );
        END IF;

        v_error := fin_validar_cuenta_medio_pago(v_id_medio, v_id_cuenta);
        IF v_error IS NOT NULL THEN
            RAISE EXCEPTION '%', v_error;
        END IF;

        UPDATE ven_comprobante_pago
        SET id_medio_pago = v_id_medio,
            numero_operacion = CASE
                WHEN v_cambia_medio
                    THEN NULLIF(TRIM(COALESCE(v_pago ->> 'numeroOperacion', '')), '')
                ELSE COALESCE(
                    NULLIF(TRIM(COALESCE(v_pago ->> 'numeroOperacion', '')), ''),
                    numero_operacion
                )
            END,
            referencia = COALESCE(
                NULLIF(TRIM(COALESCE(v_pago ->> 'referencia', '')), ''),
                referencia
            ),
            observacion = COALESCE(
                NULLIF(TRIM(COALESCE(v_pago ->> 'observacion', '')), ''),
                observacion
            ),
            id_cuenta_bancaria = v_id_cuenta,
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE id = v_id_pago;

        v_actualizados := v_actualizados + 1;
    END LOOP;

    IF v_hubo_cambio_medio THEN
        PERFORM fin_caja_refrescar_cerrada(
            v_fecha, v_id_sucursal, NULL,
            'Se cambió el medio de pago de ' || ven_describir_comprobante(p_id_comprobante, FALSE)
                || COALESCE(' · ' || v_cambios, ''),
            p_id_usuario
        );
    END IF;

    -- El medio de la cabecera es el de la línea de mayor monto (igual que al emitir).
    SELECT id_medio_pago INTO v_medio_principal
    FROM ven_comprobante_pago
    WHERE id_comprobante = p_id_comprobante AND estado = 1
    ORDER BY monto DESC, item ASC
    LIMIT 1;

    UPDATE ven_comprobante
    SET id_medio_pago = COALESCE(v_medio_principal, id_medio_pago),
        id_usuario_modificacion = COALESCE(p_id_usuario, id_usuario_modificacion),
        fecha_modificacion = NOW()
    WHERE id = p_id_comprobante
      AND id_medio_pago IS DISTINCT FROM COALESCE(v_medio_principal, id_medio_pago);

    RETURN json_build_object(
        'registro', json_build_object(
            'idComprobante', p_id_comprobante,
            'actualizados', v_actualizados,
            'pagos', (ven_obtener_comprobante(p_id_comprobante)) -> 'pagos'
        )
    );
END;
$function$;
