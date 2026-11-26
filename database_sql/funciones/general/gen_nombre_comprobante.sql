-- Nombre legible de un comprobante para textos de usuario: 'Factura F002-00002256'
DROP FUNCTION IF EXISTS public.gen_nombre_comprobante (
  p_tipo text,
  p_serie text,
  p_numero text
);

CREATE OR REPLACE FUNCTION public.gen_nombre_comprobante (p_tipo text, p_serie text, p_numero text) RETURNS text LANGUAGE sql IMMUTABLE AS $function$
    SELECT NULLIF(CONCAT_WS(' ',
        CASE UPPER(TRIM(p_tipo))
            WHEN 'NOTA_VENTA' THEN 'Nota de venta'
            WHEN 'NOTA_CREDITO' THEN 'Nota de crédito'
            WHEN 'NOTA_DEBITO' THEN 'Nota de débito'
            ELSE UPPER(LEFT(NULLIF(TRIM(p_tipo), ''), 1)) || REPLACE(LOWER(SUBSTR(TRIM(p_tipo), 2)), '_', ' ')
        END,
        NULLIF(CONCAT_WS('-', NULLIF(TRIM(p_serie), ''), NULLIF(TRIM(p_numero), '')), '')
    ), '');
$function$;
