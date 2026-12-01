-- Describe una compra o gasto para la bitácora de caja: 'la compra: Factura F002-123 de PROVEEDOR · Categoría: glosa · Medio'
DROP FUNCTION IF EXISTS public.com_describir_compra (p_id_comprobante integer);

CREATE OR REPLACE FUNCTION public.com_describir_compra (p_id_comprobante integer) RETURNS text LANGUAGE sql STABLE AS $function$
    SELECT CASE WHEN UPPER(tr.nombre) = 'GASTO_OPERATIVO' THEN 'el gasto: ' ELSE 'la compra: ' END
        || CONCAT_WS(' · ',
            CONCAT_WS(' de ',
                CASE
                    WHEN NULLIF(TRIM(c.numero), '') IS NULL THEN CONCAT_WS(' ', gen_nombre_comprobante(tc.nombre, c.serie, NULL), 'N.° interno ' || c.id)
                    ELSE gen_nombre_comprobante(tc.nombre, c.serie, c.numero)
                END,
                COALESCE(
                NULLIF(TRIM(pr.razon_social), ''),
                NULLIF(TRIM(CONCAT_WS(' ', pr.nombres, pr.apellido_paterno, pr.apellido_materno)), ''),
                pr.numero_documento
            )
            ),
            NULLIF(CONCAT_WS(': ', NULLIF(TRIM(cat.nombre), ''), LEFT(NULLIF(TRIM(c.glosa), ''), 100)), ''),
            CONCAT_WS(' op. ', INITCAP(REPLACE(mp.nombre, '_', ' ')), NULLIF(TRIM(c.numero_operacion), ''))
        )
    FROM com_comprobante_compra c
    LEFT JOIN gen_lista_opciones tc ON tc.id = c.id_tipo_comprobante
    LEFT JOIN gen_lista_opciones tr ON tr.id = c.id_tipo_registro
    LEFT JOIN gen_lista_opciones cat ON cat.id = c.id_categoria_gasto
    LEFT JOIN gen_lista_opciones mp ON mp.id = c.id_medio_pago
    LEFT JOIN cli_clientes pr ON pr.id = c.id_proveedor
    WHERE c.id = p_id_comprobante;
$function$;
