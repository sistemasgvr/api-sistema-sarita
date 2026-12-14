-- Cantidades ya devueltas (devoluciones vigentes) por línea y por producto de un comprobante
DROP FUNCTION IF EXISTS public.ven_cantidad_devuelta_linea (p_id_comprobante_detalle integer);

CREATE OR REPLACE FUNCTION public.ven_cantidad_devuelta_linea (
  p_id_comprobante_detalle integer
) RETURNS numeric LANGUAGE sql STABLE AS $function$
    SELECT COALESCE(SUM(dd.cantidad), 0)
    FROM ven_devolucion_detalle dd
    INNER JOIN ven_devolucion d ON d.id = dd.id_devolucion AND d.estado = 1
    WHERE dd.id_comprobante_detalle = p_id_comprobante_detalle
      AND dd.estado = 1;
$function$;

DROP FUNCTION IF EXISTS public.ven_cantidad_devuelta_producto (p_id_comprobante integer, p_id_producto integer);

CREATE OR REPLACE FUNCTION public.ven_cantidad_devuelta_producto (
  p_id_comprobante integer,
  p_id_producto integer
) RETURNS numeric LANGUAGE sql STABLE AS $function$
    SELECT COALESCE(SUM(dd.cantidad), 0)
    FROM ven_devolucion_detalle dd
    INNER JOIN ven_devolucion d ON d.id = dd.id_devolucion AND d.estado = 1
    WHERE d.id_comprobante = p_id_comprobante
      AND dd.id_producto = p_id_producto
      AND dd.estado = 1;
$function$;

-- Cantidad acreditada por notas de crédito vigentes (misma regla que ven_obtener_comprobante)
DROP FUNCTION IF EXISTS public.ven_cantidad_nc_producto (p_id_comprobante integer, p_id_producto integer);

CREATE OR REPLACE FUNCTION public.ven_cantidad_nc_producto (
  p_id_comprobante integer,
  p_id_producto integer
) RETURNS numeric LANGUAGE sql STABLE AS $function$
    SELECT COALESCE(SUM(nd.cantidad), 0)
    FROM ven_comprobante nc
    INNER JOIN gen_lista_opciones tc ON tc.id = nc.id_tipo_comprobante AND tc.descripcion = '07'
    INNER JOIN ven_comprobante_detalle nd
        ON nd.id_comprobante = nc.id AND nd.estado = 1 AND nd.id_producto = p_id_producto
    LEFT JOIN gen_lista_opciones es ON es.id = nc.id_estado_sunat
    WHERE nc.id_comprobante_origen = p_id_comprobante
      AND nc.estado = 1
      AND COALESCE(es.nombre, '') NOT IN ('BAJA');
$function$;

-- Códigos de las devoluciones vigentes de un comprobante (NULL si no tiene): la venta no se
-- edita, elimina ni convierte mientras tenga alguna.
DROP FUNCTION IF EXISTS public.ven_devoluciones_vigentes (p_id_comprobante integer);

CREATE OR REPLACE FUNCTION public.ven_devoluciones_vigentes (p_id_comprobante integer) RETURNS text LANGUAGE sql STABLE AS $function$
    SELECT string_agg(d.codigo, ', ' ORDER BY d.id)
    FROM ven_devolucion d
    WHERE d.id_comprobante = p_id_comprobante AND d.estado = 1
$function$;
