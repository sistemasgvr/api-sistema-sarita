-- Dashboard: total y cantidad de devoluciones vigentes en un rango
DROP FUNCTION IF EXISTS public.dash_devoluciones (
  p_fecha_desde date,
  p_fecha_hasta date,
  p_id_cliente integer
);

CREATE OR REPLACE FUNCTION public.dash_devoluciones (
  p_fecha_desde date DEFAULT NULL::date,
  p_fecha_hasta date DEFAULT NULL::date,
  p_id_cliente integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_total NUMERIC(14,2);
    v_cantidad INTEGER;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT COALESCE(SUM(d.monto), 0), COUNT(*)
    INTO v_total, v_cantidad
    FROM ven_devolucion d
    WHERE d.estado = 1
      AND (p_fecha_desde IS NULL OR d.fecha >= p_fecha_desde)
      AND (p_fecha_hasta IS NULL OR d.fecha <= p_fecha_hasta)
      AND (p_id_cliente IS NULL OR d.id_cliente = p_id_cliente);

    RETURN json_build_object('total', v_total, 'cantidad', v_cantidad);
END;
$function$;
