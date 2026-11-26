-- Describe un cobro o pago de cuenta para la bitácora de caja: 'el cobro: Factura F002-123 (cuota 2) de CLIENTE · Medio op. N'
DROP FUNCTION IF EXISTS public.fin_describir_pago (p_id_pago integer);

CREATE OR REPLACE FUNCTION public.fin_describir_pago (p_id_pago integer) RETURNS text LANGUAGE sql STABLE AS $function$
    SELECT CASE WHEN UPPER(tcu.nombre) = 'COBRAR' THEN 'el cobro: ' ELSE 'el pago: ' END
        || CONCAT_WS(' · ',
            CONCAT_WS(' de ',
                COALESCE(
                    gen_nombre_comprobante(tv.nombre, v.serie, v.numero),
                    gen_nombre_comprobante(tc.nombre, c.serie, c.numero),
                    NULLIF(TRIM(cu.numero_comprobante), ''),
                    NULLIF(TRIM(pa.numero_comprobante), ''),
                    LEFT(NULLIF(TRIM(cu.descripcion), ''), 100),
                    'cuenta sin comprobante'
                ) || COALESCE(' (cuota ' || cu.numero_cuota || COALESCE(' de ' || pa.numero_cuotas_total, '') || ')', ''),
                COALESCE(
                    NULLIF(TRIM(cu.tercero_nombre), ''),
                    COALESCE(
                    NULLIF(TRIM(te.razon_social), ''),
                    NULLIF(TRIM(CONCAT_WS(' ', te.nombres, te.apellido_paterno, te.apellido_materno)), ''),
                    te.numero_documento
                )
                )
            ),
            CONCAT_WS(' op. ', INITCAP(REPLACE(mp.nombre, '_', ' ')), NULLIF(TRIM(p.numero_operacion), ''))
        )
    FROM fin_pago p
    JOIN fin_cuenta cu ON cu.id = p.id_cuenta
    LEFT JOIN fin_cuenta pa ON pa.id = cu.id_cuenta_padre
    LEFT JOIN gen_lista_opciones tcu ON tcu.id = cu.id_tipo_cuenta
    LEFT JOIN ven_comprobante v ON v.id = COALESCE(cu.id_comprobante_venta, pa.id_comprobante_venta)
    LEFT JOIN gen_lista_opciones tv ON tv.id = v.id_tipo_comprobante
    LEFT JOIN com_comprobante_compra c ON c.id = COALESCE(cu.id_comprobante_compra, pa.id_comprobante_compra)
    LEFT JOIN gen_lista_opciones tc ON tc.id = c.id_tipo_comprobante
    LEFT JOIN cli_clientes te ON te.id = COALESCE(cu.id_tercero, pa.id_tercero)
    LEFT JOIN gen_lista_opciones mp ON mp.id = p.id_medio_pago
    WHERE p.id = p_id_pago;
$function$;
