-- Registra un pago a una cuenta por cobrar o pagar y actualiza su saldo
DROP FUNCTION IF EXISTS public.fin_registrar_pago (
  p_id_cuenta integer,
  p_tipo character varying,
  p_fecha_pago date,
  p_monto numeric,
  p_id_medio_pago integer,
  p_id_cuenta_bancaria integer,
  p_numero_operacion character varying,
  p_referencia character varying,
  p_observacion character varying,
  p_id_usuario integer,
  p_id_sucursal integer
);

CREATE OR REPLACE FUNCTION public.fin_registrar_pago (
  p_id_cuenta integer,
  p_tipo character varying,
  p_fecha_pago date DEFAULT NULL::date,
  p_monto numeric DEFAULT NULL::numeric,
  p_id_medio_pago integer DEFAULT NULL::integer,
  p_id_cuenta_bancaria integer DEFAULT NULL::integer,
  p_numero_operacion character varying DEFAULT NULL::character varying,
  p_referencia character varying DEFAULT NULL::character varying,
  p_observacion character varying DEFAULT NULL::character varying,
  p_id_usuario integer DEFAULT NULL::integer,
  p_id_sucursal integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_tipo     INT;
    v_cuenta      fin_cuenta%ROWTYPE;
    v_saldo       NUMERIC(12,2);
    v_monto       NUMERIC(12,2);
    v_nuevo_saldo NUMERIC(12,2);
    v_id_pago     INT;
    v_err_caja TEXT;
    v_id_sucursal INT;
    v_id_sucursal_cuenta INT;
    v_fecha_minima DATE;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_id_medio_pago IS NULL THEN
        RETURN json_build_object('registro', NULL, 'error', 'El medio de pago es obligatorio');
    END IF;

    v_id_sucursal_cuenta := fin_sucursal_de_cuenta(p_id_cuenta);
    IF p_id_sucursal IS NOT NULL
       AND v_id_sucursal_cuenta IS NOT NULL
       AND p_id_sucursal <> v_id_sucursal_cuenta
    THEN
        RETURN json_build_object(
            'registro', NULL,
            'error', 'La sucursal del pago no coincide con la sucursal de la cuenta'
        );
    END IF;
    v_id_sucursal := COALESCE(v_id_sucursal_cuenta, p_id_sucursal);

    -- Solo el efectivo exige la caja abierta; con otros medios se recalcula el arqueo si estaba cerrada.
    IF fin_medio_pago_flag(p_id_medio_pago, 'ES_EFECTIVO') THEN
        v_err_caja := fin_caja_assert_abierta(COALESCE(p_fecha_pago, CURRENT_DATE), v_id_sucursal);
        IF v_err_caja IS NOT NULL THEN
            RETURN json_build_object('registro', NULL, 'error', v_err_caja);
        END IF;
    END IF;

    v_err_caja := fin_validar_cuenta_medio_pago(p_id_medio_pago, p_id_cuenta_bancaria);
    IF v_err_caja IS NOT NULL THEN
        RETURN json_build_object('registro', NULL, 'error', v_err_caja);
    END IF;

    SELECT glo.id INTO v_id_tipo
    FROM gen_lista_opciones glo
    JOIN gen_lista gl ON gl.id = glo.id_lista
    WHERE gl.nombre = 'TipoCuentaFinanciera'
      AND glo.nombre = UPPER(p_tipo)
    LIMIT 1;

    SELECT * INTO v_cuenta
    FROM fin_cuenta
    WHERE id = p_id_cuenta AND estado = 1
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN json_build_object('registro', NULL, 'error', 'La cuenta no existe o está inactiva');
    END IF;

    IF v_id_tipo IS NOT NULL AND v_cuenta.id_tipo_cuenta <> v_id_tipo THEN
        RETURN json_build_object('registro', NULL, 'error', 'La cuenta no corresponde al tipo indicado');
    END IF;

    IF v_cuenta.numero_cuotas_total IS NOT NULL THEN
        RETURN json_build_object('registro', NULL, 'error',
            'Esta cuenta es un plan de cuotas: registra el pago sobre la cuota correspondiente');
    END IF;

    v_saldo := fin_redondear_monto(
        COALESCE(v_cuenta.monto_saldo, v_cuenta.monto_pendiente - COALESCE(v_cuenta.monto_abonado, 0))
    );
    v_monto := fin_redondear_monto(p_monto);

    IF v_monto IS NULL OR v_monto <= 0 THEN
        RETURN json_build_object('registro', NULL, 'error', 'El monto debe ser mayor a cero');
    END IF;

    IF v_monto > v_saldo THEN
        RETURN json_build_object('registro', NULL, 'error', 'El monto excede el saldo pendiente');
    END IF;

    -- El límite es la fecha de venta: el comprobante puede emitirse días después.
    v_fecha_minima := fin_fecha_minima_pago(p_id_cuenta);
    IF COALESCE(p_fecha_pago, CURRENT_DATE) < v_fecha_minima THEN
        RETURN json_build_object(
            'registro', NULL,
            'error', format(
                'La fecha del pago (%s) no puede ser anterior a la fecha de %s (%s)',
                to_char(COALESCE(p_fecha_pago, CURRENT_DATE), 'DD/MM/YYYY'),
                CASE WHEN v_fecha_minima < v_cuenta.fecha_emision THEN 'venta' ELSE 'emisión de la cuenta' END,
                to_char(v_fecha_minima, 'DD/MM/YYYY')
            )
        );
    END IF;

    INSERT INTO fin_pago (
        id_cuenta, fecha_pago, monto,
        id_medio_pago, id_cuenta_bancaria, numero_operacion,
        referencia, observacion, id_sucursal, id_usuario_creacion
    ) VALUES (
        p_id_cuenta,
        COALESCE(p_fecha_pago, CURRENT_DATE),
        v_monto,
        p_id_medio_pago,
        p_id_cuenta_bancaria,
        NULLIF(TRIM(p_numero_operacion), ''),
        NULLIF(TRIM(p_referencia), ''),
        NULLIF(TRIM(p_observacion), ''),
        v_id_sucursal,
        p_id_usuario
    )
    RETURNING id INTO v_id_pago;

    v_nuevo_saldo := fin_redondear_monto(v_saldo - v_monto);

    IF v_nuevo_saldo <= 0 THEN
        UPDATE fin_cuenta
           SET monto_abonado = fin_redondear_monto(monto_pendiente),
               monto_saldo   = 0,
               id_usuario_modificacion = p_id_usuario,
               fecha_modificacion = NOW()
         WHERE id = p_id_cuenta;
        v_nuevo_saldo := 0;
    ELSE
        UPDATE fin_cuenta
           SET monto_abonado = fin_redondear_monto(COALESCE(monto_abonado, 0) + v_monto),
               monto_saldo   = v_nuevo_saldo,
               id_usuario_modificacion = p_id_usuario,
               fecha_modificacion = NOW()
         WHERE id = p_id_cuenta;
    END IF;

    IF v_cuenta.id_cuenta_padre IS NOT NULL THEN
        PERFORM fin_refrescar_cabecera_plan(v_cuenta.id_cuenta_padre);
    END IF;

    IF NOT fin_medio_pago_flag(p_id_medio_pago, 'ES_EFECTIVO') THEN
        PERFORM fin_caja_refrescar_cerrada(
            COALESCE(p_fecha_pago, CURRENT_DATE), v_id_sucursal, v_monto,
            'Se registró ' || fin_describir_pago(v_id_pago),
            p_id_usuario
        );
    END IF;

    RETURN json_build_object(
        'registro', json_build_object(
            'id', v_id_pago,
            'idCuenta', p_id_cuenta,
            'monto', v_monto,
            'saldoRestante', v_nuevo_saldo
        )
    );
END;
$function$;
