-- Comprobantes que son la misma venta: la VSD/NV y la boleta o factura emitida desde ella.
-- La entrega (orden de salida y reparto) se registra en uno solo de los dos y vale para ambos.
-- Siempre incluye el propio p_id.
DROP FUNCTION IF EXISTS public.ven_ids_misma_venta (p_id integer);

CREATE OR REPLACE FUNCTION public.ven_ids_misma_venta (p_id integer) RETURNS TABLE (id integer) LANGUAGE sql STABLE AS $function$
    SELECT p_id
    UNION
    SELECT CASE WHEN der.id = p_id THEN ori.id ELSE der.id END
    FROM ven_comprobante der
    JOIN ven_comprobante ori ON ori.id = der.id_comprobante_origen AND ori.estado = 1
    JOIN gen_lista_opciones td ON td.id = der.id_tipo_comprobante AND td.descripcion IN ('01', '03')
    JOIN gen_lista_opciones tori ON tori.id = ori.id_tipo_comprobante AND UPPER(tori.descripcion) IN ('NV', 'VSD')
    WHERE der.estado = 1
      AND (der.id = p_id OR der.id_comprobante_origen = p_id);
$function$;
