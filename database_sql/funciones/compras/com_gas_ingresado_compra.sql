-- Gas que ya ingresó al stock al llegar, sin comprobante, los cilindros que cubre una compra de recarga
-- (cantidad_gas_llegada), frente a lo que la compra factura. En la unidad del producto.
--   · completo: todos sus cilindros de ese gas ya ingresaron, así que la compra debe llevar esa cantidad;
--   · maximo: lo ingresado más la capacidad de los demás (NULL si alguno no tiene capacidad).
-- p_id_detalle y p_cantidad evalúan una línea con otra cantidad antes de guardarla.
DROP FUNCTION IF EXISTS public.com_gas_ingresado_compra (
  p_id_comprobante integer,
  p_id_detalle integer,
  p_cantidad numeric
);

CREATE OR REPLACE FUNCTION public.com_gas_ingresado_compra (
  p_id_comprobante integer,
  p_id_detalle integer DEFAULT NULL::integer,
  p_cantidad numeric DEFAULT NULL::numeric
) RETURNS TABLE (
  id_producto integer,
  ingresado numeric,
  facturado numeric,
  maximo numeric,
  completo boolean
) LANGUAGE sql STABLE AS $function$
    SELECT g.id_producto_gas,
           g.ingresado,
           COALESCE((
               SELECT SUM(inv_convertir_a_unidad_producto(
                   cd.id_producto,
                   CASE WHEN cd.id = p_id_detalle THEN p_cantidad ELSE cd.cantidad END,
                   cd.id_unidad_medida
               ))
               FROM com_comprobante_compra_detalle cd
               WHERE cd.id_comprobante = p_id_comprobante AND cd.estado = 1 AND cd.id_producto = g.id_producto_gas
           ), 0),
           g.maximo,
           g.completo
    FROM (
        SELECT x.id_producto_gas,
               SUM(x.anotado) AS ingresado,
               CASE WHEN BOOL_AND(COALESCE(x.anotado, x.capacidad) IS NOT NULL)
                    THEN SUM(COALESCE(x.anotado, x.capacidad)) END AS maximo,
               BOOL_AND(x.anotado IS NOT NULL) AS completo
        FROM (
            SELECT cr.id_producto_gas,
                   bal_peso_recarga_balon(cr.id_balon) AS capacidad,
                   inv_convertir_a_unidad_producto(cr.id_producto_gas, dd.cantidad_gas_llegada, tb.id_unidad_medida) AS anotado
            FROM com_comprobante_compra c
            CROSS JOIN LATERAL bal_cilindros_recarga_planta(c.id_doc_salida) cr
            JOIN doc_salida_detalle dd ON dd.id = cr.id_detalle
            JOIN bal_balon b ON b.id = cr.id_balon
            LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
            WHERE c.id = p_id_comprobante
              AND cr.id_comprobante_compra = c.id
              AND cr.id_producto_gas IS NOT NULL
        ) x
        GROUP BY x.id_producto_gas
        HAVING COUNT(x.anotado) > 0
    ) g;
$function$;
