-- Recalcula el arqueo de las cajas cerradas que toca un cambio de pago de compra sin efectivo
DROP FUNCTION IF EXISTS public.com_refrescar_caja_compra (
  p_antes jsonb,
  p_despues jsonb,
  p_observacion character varying,
  p_id_usuario integer
);

CREATE OR REPLACE FUNCTION public.com_refrescar_caja_compra (
  p_antes jsonb,
  p_despues jsonb,
  p_observacion character varying DEFAULT NULL::character varying,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    v_caja RECORD;
    v_observacion TEXT;
BEGIN
    IF p_antes IS NOT DISTINCT FROM p_despues THEN
        RETURN;
    END IF;

    v_observacion := COALESCE(p_observacion, 'Se registró una compra sin efectivo');

    -- En una corrección dice qué cambió.
    IF p_antes IS NOT NULL AND p_despues IS NOT NULL THEN
        IF (p_antes->>'monto')::NUMERIC IS DISTINCT FROM (p_despues->>'monto')::NUMERIC THEN
            v_observacion := v_observacion || format(
                ' · monto S/ %s → S/ %s',
                to_char((p_antes->>'monto')::NUMERIC, 'FM999999990.00'),
                to_char((p_despues->>'monto')::NUMERIC, 'FM999999990.00')
            );
        END IF;

        IF p_antes->>'idMedioPago' IS DISTINCT FROM p_despues->>'idMedioPago' THEN
            v_observacion := v_observacion || COALESCE((
                SELECT ' · antes ' || INITCAP(REPLACE(lo.nombre, '_', ' '))
                FROM gen_lista_opciones lo
                WHERE lo.id = (p_antes->>'idMedioPago')::INTEGER
            ), '');
        END IF;
    END IF;

    -- Los pagos en efectivo ya pasaron por com_assert_caja_compra (caja abierta): solo quedan los demás.
    FOR v_caja IN
        -- Un solo comentario por caja, con el monto final.
        SELECT DISTINCT ON ((p->>'fecha')::DATE, (p->>'idSucursal')::INTEGER)
               (p->>'fecha')::DATE AS fecha, (p->>'idSucursal')::INTEGER AS id_sucursal,
               (p->>'monto')::NUMERIC AS monto
        FROM unnest(ARRAY[p_antes, p_despues]) WITH ORDINALITY AS t(p, orden)
        WHERE p IS NOT NULL
          AND p->>'fecha' IS NOT NULL
          AND NOT COALESCE((p->>'esEfectivo')::BOOLEAN, FALSE)
        ORDER BY (p->>'fecha')::DATE, (p->>'idSucursal')::INTEGER, t.orden DESC
    LOOP
        PERFORM fin_caja_refrescar_cerrada(
            v_caja.fecha, v_caja.id_sucursal, v_caja.monto,
            v_observacion,
            p_id_usuario
        );
    END LOOP;
END;
$function$;
