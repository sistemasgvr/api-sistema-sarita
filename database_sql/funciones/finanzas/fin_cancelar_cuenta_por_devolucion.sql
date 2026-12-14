-- Descuenta de las cuentas por cobrar de una venta hasta p_monto por una devolución
-- (cuotas en orden): abono AJUSTE_DEVOLUCION (no mueve caja) con el motivo. Devuelve lo descontado.
DROP FUNCTION IF EXISTS public.fin_cancelar_cuenta_por_devolucion (
  p_id_comprobante integer,
  p_codigo_devolucion character varying,
  p_motivo character varying,
  p_fecha date,
  p_id_usuario integer
);
DROP FUNCTION IF EXISTS public.fin_cancelar_cuenta_por_devolucion (
  p_id_comprobante integer,
  p_monto numeric,
  p_codigo_devolucion character varying,
  p_motivo character varying,
  p_fecha date,
  p_id_usuario integer
);

CREATE OR REPLACE FUNCTION public.fin_cancelar_cuenta_por_devolucion (
  p_id_comprobante integer,
  p_monto numeric,
  p_codigo_devolucion character varying,
  p_motivo character varying DEFAULT NULL::character varying,
  p_fecha date DEFAULT NULL::date,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS numeric LANGUAGE plpgsql AS $function$
DECLARE
    v_id_medio INT;
    v_cuenta RECORD;
    v_total NUMERIC(12,2) := 0;
    v_padre INT;
    v_restante NUMERIC(12,2) := fin_redondear_monto(p_monto);
    v_aplicar NUMERIC(12,2);
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_id_comprobante IS NULL OR v_restante IS NULL OR v_restante <= 0 THEN
        RETURN 0;
    END IF;

    SELECT o.id INTO v_id_medio
    FROM gen_lista_opciones o
    JOIN gen_lista l ON l.id = o.id_lista AND l.nombre = 'MedioPago'
    WHERE UPPER(o.nombre) = 'AJUSTE_DEVOLUCION' AND o.estado = 1
    LIMIT 1;
    IF v_id_medio IS NULL THEN
        RAISE EXCEPTION
            'Falta el medio de pago AJUSTE_DEVOLUCION en el catálogo MedioPago (con fin_medio_pago_config.afecta_caja=false)'
            USING ERRCODE = '22023';
    END IF;

    -- Misma selección de cuentas que la nota de crédito: la cuenta simple o las cuotas del plan.
    FOR v_cuenta IN
        SELECT h.id, h.id_cuenta_padre, fin_redondear_monto(COALESCE(h.monto_saldo, 0)) AS saldo
        FROM fin_cuenta h
        WHERE h.estado = 1
          AND fin_redondear_monto(COALESCE(h.monto_saldo, 0)) > 0
          AND (
              (h.id_comprobante_venta = p_id_comprobante AND h.id_cuenta_padre IS NULL AND h.numero_cuotas_total IS NULL)
              OR h.id_cuenta_padre IN (
                  SELECT fc.id FROM fin_cuenta fc
                  WHERE fc.id_comprobante_venta = p_id_comprobante AND fc.estado = 1 AND fc.id_cuenta_padre IS NULL
              )
          )
        ORDER BY COALESCE(h.numero_cuota, 0), h.fecha_vencimiento, h.id
        FOR UPDATE
    LOOP
        EXIT WHEN v_restante <= 0;
        v_aplicar := LEAST(v_restante, v_cuenta.saldo);
        INSERT INTO fin_pago (
            id_cuenta, fecha_pago, monto, id_medio_pago,
            referencia, observacion, id_sucursal, id_usuario_creacion
        ) VALUES (
            v_cuenta.id,
            COALESCE(p_fecha, CURRENT_DATE),
            v_aplicar,
            v_id_medio,
            p_codigo_devolucion,
            LEFT(format('Descuento por devolución %s: %s', p_codigo_devolucion, COALESCE(NULLIF(TRIM(p_motivo), ''), 'sin motivo')), 500),
            fin_sucursal_de_cuenta(v_cuenta.id),
            p_id_usuario
        );

        UPDATE fin_cuenta
        SET monto_abonado = fin_redondear_monto(COALESCE(monto_abonado, 0) + v_aplicar),
            monto_saldo = fin_redondear_monto(GREATEST(COALESCE(monto_saldo, 0) - v_aplicar, 0)),
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE id = v_cuenta.id;

        v_padre := v_cuenta.id_cuenta_padre;
        IF v_padre IS NOT NULL THEN
            PERFORM fin_refrescar_cabecera_plan(v_padre);
        END IF;

        v_total := v_total + v_aplicar;
        v_restante := v_restante - v_aplicar;
    END LOOP;

    RETURN v_total;
END;
$function$;
