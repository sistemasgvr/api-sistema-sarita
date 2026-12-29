-- Valida los cilindros que cubre una compra de recarga en planta externa. NULL = correcto.
DROP FUNCTION IF EXISTS public.com_validar_cilindros_compra (
  p_id_doc_salida integer,
  p_balones integer[],
  p_id_comprobante integer
);

CREATE OR REPLACE FUNCTION public.com_validar_cilindros_compra (
  p_id_doc_salida integer,
  p_balones integer[],
  p_id_comprobante integer DEFAULT NULL::integer
) RETURNS text LANGUAGE plpgsql STABLE AS $function$
DECLARE
    v_rechazo TEXT;
BEGIN
    IF COALESCE(cardinality(p_balones), 0) = 0 THEN
        RETURN 'Marca al menos un cilindro que cubra este comprobante';
    END IF;

    SELECT string_agg(COALESCE(b.codigo_balon, '#' || x), ', ') INTO v_rechazo
    FROM unnest(p_balones) x
    LEFT JOIN bal_balon b ON b.id = x
    WHERE NOT EXISTS (SELECT 1 FROM bal_cilindros_recarga_planta(p_id_doc_salida) c WHERE c.id_balon = x);

    IF v_rechazo IS NOT NULL THEN
        RETURN format('El cilindro %s no pertenece a la orden de recarga', v_rechazo);
    END IF;

    SELECT string_agg(
               format('%s (%s)', b.codigo_balon,
                      COALESCE(NULLIF(TRIM(CONCAT_WS('-', cc.serie, cc.numero)), ''), 'compra #' || cc.id)),
               ', ' ORDER BY c.item
           )
    INTO v_rechazo
    FROM bal_cilindros_recarga_planta(p_id_doc_salida) c
    JOIN bal_balon b ON b.id = c.id_balon
    JOIN com_comprobante_compra cc ON cc.id = c.id_comprobante_compra
    WHERE c.id_balon = ANY (p_balones)
      AND cc.id IS DISTINCT FROM p_id_comprobante;

    IF v_rechazo IS NOT NULL THEN
        RETURN format('Ya tiene comprobante de compra el cilindro %s', v_rechazo);
    END IF;

    RETURN NULL;
END;
$function$;
