-- Situación de cada cilindro de una guía de recarga en planta externa: si llegó y qué compra lo cubre.
-- Única fuente de esa regla. Que llegó lo prueba su movimiento de inventario: el ingreso registrado
-- en la guía o, en guías antiguas, el recojo (por_recojo). Una compra anulada no cubre nada.
DROP FUNCTION IF EXISTS public.bal_cilindros_recarga_planta (p_id_doc_salida integer);

CREATE OR REPLACE FUNCTION public.bal_cilindros_recarga_planta (p_id_doc_salida integer) RETURNS TABLE (
  id_detalle integer,
  item integer,
  id_balon integer,
  id_producto_gas integer,
  llego boolean,
  por_recojo boolean,
  fecha_llegada date,
  id_almacen_llegada integer,
  id_comprobante_compra integer
) LANGUAGE sql STABLE AS $function$
    SELECT
        dd.id,
        dd.item,
        dd.id_balon,
        COALESCE(b.id_producto_gas, tb.id_gas),
        mov.planta OR mov.recojo,
        mov.recojo AND NOT mov.planta,
        CASE WHEN mov.planta OR mov.recojo THEN COALESCE(dd.fecha_llegada, d.fecha_llegada_almacen) END,
        CASE WHEN mov.planta OR mov.recojo
             THEN COALESCE(dd.id_almacen_llegada, d.id_almacen_retorno, d.id_almacen) END,
        c.id
    FROM doc_salida_detalle dd
    JOIN doc_salida d ON d.id = dd.id_doc_salida
    JOIN bal_balon b ON b.id = dd.id_balon
    LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
    LEFT JOIN com_comprobante_compra c ON c.id = dd.id_comprobante_compra AND c.estado = 1
    CROSS JOIN LATERAL (
        SELECT
            COALESCE(BOOL_OR(tm.nombre = 'ENTRADA_PLANTA_EXTERNA' AND m.id_documento_detalle = dd.id), FALSE) AS planta,
            COALESCE(BOOL_OR(
                tm.nombre = 'ENTRADA_LLENADO' AND td.nombre = 'RECARGA' AND m.id_documento_origen = d.id
            ), FALSE) AS recojo
        FROM inv_movimiento m
        JOIN gen_lista_opciones tm ON tm.id = m.id_tipo_movimiento
        LEFT JOIN gen_lista_opciones td ON td.id = m.id_tipo_documento_origen
        WHERE m.estado = 1
          AND m.naturaleza = 'BALON'
          AND m.id_balon = dd.id_balon
    ) mov
    WHERE dd.id_doc_salida = p_id_doc_salida
      AND dd.estado = 1
    ORDER BY dd.item;
$function$;
