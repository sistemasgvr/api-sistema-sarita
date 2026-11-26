-- Describe una venta para la bitácora de caja: 'la venta: Factura F002-123 de CLIENTE · Medios'
DROP FUNCTION IF EXISTS public.ven_describir_comprobante (
  p_id_comprobante integer,
  p_con_medios boolean
);

CREATE OR REPLACE FUNCTION public.ven_describir_comprobante (
  p_id_comprobante integer,
  p_con_medios boolean DEFAULT TRUE
) RETURNS text LANGUAGE sql STABLE AS $function$
    SELECT CASE WHEN UPPER(tc.nombre) IN ('NOTA_CREDITO', 'NOTA_DEBITO') THEN 'la nota: ' ELSE 'la venta: ' END
        || CONCAT_WS(' · ',
            CONCAT_WS(' de ',
                gen_nombre_comprobante(tc.nombre, c.serie, c.numero),
                COALESCE(
                NULLIF(TRIM(cl.razon_social), ''),
                NULLIF(TRIM(CONCAT_WS(' ', cl.nombres, cl.apellido_paterno, cl.apellido_materno)), ''),
                cl.numero_documento
            )
            ),
            CASE WHEN p_con_medios THEN (
                SELECT STRING_AGG(m.medio, ' + ' ORDER BY m.item)
                FROM (
                    SELECT MIN(cp.item) AS item, INITCAP(REPLACE(mp.nombre, '_', ' ')) AS medio
                    FROM ven_comprobante_pago cp
                    JOIN gen_lista_opciones mp ON mp.id = cp.id_medio_pago
                    WHERE cp.id_comprobante = c.id AND cp.estado = 1
                    GROUP BY mp.nombre
                ) m
            ) END
        )
    FROM ven_comprobante c
    LEFT JOIN gen_lista_opciones tc ON tc.id = c.id_tipo_comprobante
    LEFT JOIN cli_clientes cl ON cl.id = c.id_cliente
    WHERE c.id = p_id_comprobante;
$function$;
