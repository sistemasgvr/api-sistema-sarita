-- Reparto sin terminar (ni realizado ni cancelado) de una orden de salida; sin filas = no tiene.
-- aviso = motivo por el que la guía aún no admite compras ni ingresos.
DROP FUNCTION IF EXISTS public.age_reparto_activo_orden (p_id_doc_salida integer);

CREATE OR REPLACE FUNCTION public.age_reparto_activo_orden (p_id_doc_salida integer) RETURNS TABLE (id integer, nombre_estado text, aviso text) LANGUAGE sql STABLE AS $function$
    SELECT a.id,
           UPPER(TRIM(COALESCE(ea.nombre, 'PENDIENTE'))),
           format('La guía de recarga %s tiene el reparto #%s activo (%s). Termínalo', ds.numero, a.id,
                  LOWER(REPLACE(TRIM(COALESCE(ea.nombre, 'PENDIENTE')), '_', ' ')))
    FROM age_actividad a
    JOIN doc_salida ds ON ds.id = a.id_doc_salida
    JOIN gen_lista_opciones ta ON ta.id = a.id_tipo_actividad
    LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
    WHERE a.id_doc_salida = p_id_doc_salida
      AND a.estado = 1
      AND UPPER(TRIM(ta.nombre)) = 'REPARTO'
      AND COALESCE(UPPER(TRIM(ea.nombre)), '') NOT IN ('REALIZADA', 'CANCELADA', 'CANCELADO')
    ORDER BY a.id DESC
    LIMIT 1;
$function$;
