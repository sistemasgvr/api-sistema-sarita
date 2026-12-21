-- El límite de la fecha de pago pasa de la emisión del comprobante a la fecha de venta.
-- Caso: F002-00000308, vendida el 19/12/2026 y emitida el 21/12/2026, no dejaba cobrar el 19 ni el 20.
-- Modifica solo las líneas necesarias de la versión instalada; se puede ejecutar más de una vez.
BEGIN;

-- Primera fecha en que se puede registrar un pago de la cuenta: la fecha de venta si es
-- anterior a la emisión del comprobante; si no, la emisión. Las cuotas usan la venta de su plan.
CREATE OR REPLACE FUNCTION public.fin_fecha_minima_pago (p_id_cuenta integer) RETURNS date LANGUAGE sql STABLE AS $function$
    SELECT LEAST(fc.fecha_emision, vc.fecha_venta)
    FROM fin_cuenta fc
    LEFT JOIN fin_cuenta padre ON padre.id = fc.id_cuenta_padre
    LEFT JOIN ven_comprobante vc ON vc.id = COALESCE(fc.id_comprobante_venta, padre.id_comprobante_venta)
    WHERE fc.id = p_id_cuenta;
$function$;

DO $mig$
DECLARE
    v_cambio record;
    v_funcion text;
    v_def text;
BEGIN
    FOREACH v_funcion IN ARRAY ARRAY['fin_registrar_pago', 'fin_obtener_cuenta', 'fin_listar_cuentas'] LOOP
        SELECT replace(pg_get_functiondef(p.oid), chr(13), '') INTO STRICT v_def
        FROM pg_proc p
        WHERE p.pronamespace = 'public'::regnamespace AND p.proname = v_funcion;

        CONTINUE WHEN position('fin_fecha_minima_pago' IN v_def) > 0;

        FOR v_cambio IN
            SELECT * FROM (VALUES
            (1, 'fin_registrar_pago', 'v_id_sucursal_cuenta INT;',
             'v_id_sucursal_cuenta INT;
    v_fecha_minima DATE;'),
            (2, 'fin_registrar_pago', 'IF COALESCE(p_fecha_pago, CURRENT_DATE) < v_cuenta.fecha_emision THEN',
             '-- El límite es la fecha de venta: el comprobante puede emitirse días después.
    v_fecha_minima := fin_fecha_minima_pago(p_id_cuenta);
    IF COALESCE(p_fecha_pago, CURRENT_DATE) < v_fecha_minima THEN'),
            (3, 'fin_registrar_pago', 'no puede ser anterior a la fecha de emisión de la cuenta (%s)',
             'no puede ser anterior a la fecha de %s (%s)'),
            (4, 'fin_registrar_pago', 'to_char(v_cuenta.fecha_emision, ''DD/MM/YYYY'')',
             'CASE WHEN v_fecha_minima < v_cuenta.fecha_emision THEN ''venta'' ELSE ''emisión de la cuenta'' END,
                to_char(v_fecha_minima, ''DD/MM/YYYY'')'),
            (5, 'fin_obtener_cuenta', 'fc.fecha_emision,',
             'fc.fecha_emision,
            fin_fecha_minima_pago(fc.id) AS fecha_minima_pago,'),
            (6, 'fin_listar_cuentas', 'SELECT * FROM filtrados',
             'SELECT f.*, fin_fecha_minima_pago(f.id) AS fecha_minima_pago
        FROM filtrados f')
            ) AS t(orden, funcion, ancla, nuevo)
            WHERE funcion = v_funcion
            ORDER BY orden
        LOOP
            IF (length(v_def) - length(replace(v_def, v_cambio.ancla, ''))) / length(v_cambio.ancla) <> 1 THEN
                RAISE EXCEPTION 'No se encontró una única coincidencia en %: %', v_funcion, v_cambio.ancla;
            END IF;
            v_def := replace(v_def, v_cambio.ancla, v_cambio.nuevo);
        END LOOP;

        EXECUTE v_def;
    END LOOP;
END;
$mig$;

COMMIT;
