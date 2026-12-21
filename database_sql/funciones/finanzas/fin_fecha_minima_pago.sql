-- Primera fecha en que se puede registrar un pago de la cuenta: la fecha de venta si es
-- anterior a la emisión del comprobante; si no, la emisión. Las cuotas usan la venta de su plan.
CREATE OR REPLACE FUNCTION public.fin_fecha_minima_pago (p_id_cuenta integer) RETURNS date LANGUAGE sql STABLE AS $function$
    SELECT LEAST(fc.fecha_emision, vc.fecha_venta)
    FROM fin_cuenta fc
    LEFT JOIN fin_cuenta padre ON padre.id = fc.id_cuenta_padre
    LEFT JOIN ven_comprobante vc ON vc.id = COALESCE(fc.id_comprobante_venta, padre.id_comprobante_venta)
    WHERE fc.id = p_id_cuenta;
$function$;
