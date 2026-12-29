-- Ajusta el gas ingresado por la guía de recarga vinculada a la compra (no hace nada si no tiene guía)
DROP FUNCTION IF EXISTS public.com_sincronizar_gas_recarga_compra (p_id_comprobante integer, p_id_usuario_auditoria integer);

CREATE OR REPLACE FUNCTION public.com_sincronizar_gas_recarga_compra (
  p_id_comprobante integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    v_id_doc_salida INTEGER;
BEGIN
    SELECT d.id INTO v_id_doc_salida
    FROM com_comprobante_compra c
    JOIN doc_salida d ON d.id = c.id_doc_salida AND d.estado = 1
    WHERE c.id = p_id_comprobante AND c.estado = 1;

    IF FOUND THEN
        PERFORM bal_sincronizar_gas_retorno_planta(v_id_doc_salida, p_id_usuario_auditoria);
    END IF;
END;
$function$;
