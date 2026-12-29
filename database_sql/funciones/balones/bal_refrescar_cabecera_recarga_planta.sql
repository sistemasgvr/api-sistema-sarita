-- La cabecera de la guía de recarga apunta a su última compra vigente (la leen Actividades y otras consultas)
DROP FUNCTION IF EXISTS public.bal_refrescar_cabecera_recarga_planta (p_id_doc_salida integer, p_id_usuario_auditoria integer);

CREATE OR REPLACE FUNCTION public.bal_refrescar_cabecera_recarga_planta (
  p_id_doc_salida integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS void LANGUAGE sql AS $function$
    UPDATE doc_salida d
    SET id_comprobante_compra = u.id,
        serie_factura = CASE WHEN u.id IS NOT NULL THEN d.serie_factura END,
        numero_factura = CASE WHEN u.id IS NOT NULL THEN d.numero_factura END,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    FROM (
        SELECT MAX(c.id) AS id
        FROM com_comprobante_compra c
        WHERE c.id_doc_salida = p_id_doc_salida AND c.estado = 1
    ) u
    WHERE d.id = p_id_doc_salida;
$function$;
