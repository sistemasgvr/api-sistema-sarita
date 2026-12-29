-- El gas que ya ingresó al llegar sus cilindros no se cambia desde la compra: solo se le asocia el
-- comprobante. Devuelve el motivo del rechazo; NULL = correcto.
DROP FUNCTION IF EXISTS public.com_validar_gas_ingresado_compra (
  p_id_comprobante integer,
  p_id_producto integer,
  p_id_detalle integer,
  p_cantidad numeric
);

CREATE OR REPLACE FUNCTION public.com_validar_gas_ingresado_compra (
  p_id_comprobante integer,
  p_id_producto integer DEFAULT NULL::integer,
  p_id_detalle integer DEFAULT NULL::integer,
  p_cantidad numeric DEFAULT NULL::numeric
) RETURNS text LANGUAGE plpgsql STABLE AS $function$
DECLARE
    -- Diferencia que puede dejar la conversión de unidades
    c_tolerancia CONSTANT NUMERIC := 0.005;
    v_gas RECORD;
BEGIN
    FOR v_gas IN
        SELECT g.*, p.nombre, COALESCE(' ' || um.nombre, '') AS unidad
        FROM com_gas_ingresado_compra(p_id_comprobante, p_id_detalle, p_cantidad) g
        JOIN pro_producto p ON p.id = g.id_producto
        LEFT JOIN gen_lista_opciones um ON um.id = p.id_unidad_medida
        WHERE p_id_producto IS NULL OR g.id_producto = p_id_producto
        ORDER BY p.nombre
    LOOP
        IF v_gas.completo AND ABS(v_gas.facturado - v_gas.ingresado) > c_tolerancia THEN
            RETURN format(
                '%s: ya ingresaron %s%s al llegar los cilindros y esa cantidad no se puede cambiar en la compra',
                v_gas.nombre, TRIM_SCALE(v_gas.ingresado), v_gas.unidad
            );
        ELSIF NOT v_gas.completo AND v_gas.facturado <= v_gas.ingresado + c_tolerancia THEN
            RETURN format(
                '%s: la cantidad debe superar %s%s, que ya ingresaron al llegar parte de los cilindros',
                v_gas.nombre, TRIM_SCALE(v_gas.ingresado), v_gas.unidad
            );
        ELSIF NOT v_gas.completo AND v_gas.facturado > v_gas.maximo + c_tolerancia THEN
            RETURN format(
                '%s: la cantidad no puede pasar de %s%s (lo que ya ingresó más la capacidad de los demás cilindros)',
                v_gas.nombre, TRIM_SCALE(v_gas.maximo), v_gas.unidad
            );
        END IF;
    END LOOP;

    RETURN NULL;
END;
$function$;
