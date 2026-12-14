-- Lista devoluciones con filtros de texto, cliente y rango de fechas
DROP FUNCTION IF EXISTS public.ven_listar_devoluciones (
  p_buscar character varying,
  p_limite integer,
  p_offset integer,
  p_id_cliente integer,
  p_fecha_desde date,
  p_fecha_hasta date,
  p_incluir_anuladas boolean
);

CREATE OR REPLACE FUNCTION public.ven_listar_devoluciones (
  p_buscar character varying DEFAULT NULL::character varying,
  p_limite integer DEFAULT 10,
  p_offset integer DEFAULT 0,
  p_id_cliente integer DEFAULT NULL::integer,
  p_fecha_desde date DEFAULT NULL::date,
  p_fecha_hasta date DEFAULT NULL::date,
  p_incluir_anuladas boolean DEFAULT FALSE
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_total BIGINT;
    v_registros JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    WITH filas AS (
        SELECT
            d.id, d.codigo, d.fecha, d.id_comprobante,
            c.serie || '-' || c.numero AS comprobante,
            d.id_cliente,
            COALESCE(
                NULLIF(TRIM(cl.razon_social), ''),
                NULLIF(TRIM(CONCAT_WS(' ', cl.nombres, cl.apellido_paterno, cl.apellido_materno)), ''),
                ''
            ) AS nombre_cliente,
            d.monto, d.monto_aplicado_deuda, d.monto_reembolso, d.monto_garantia,
            mp.nombre AS nombre_medio_pago,
            mo.descripcion AS nombre_motivo,
            d.estado
        FROM ven_devolucion d
        JOIN ven_comprobante c ON c.id = d.id_comprobante
        LEFT JOIN cli_clientes cl ON cl.id = d.id_cliente
        LEFT JOIN gen_lista_opciones mp ON mp.id = d.id_medio_pago
        LEFT JOIN gen_lista_opciones mo ON mo.id = d.id_motivo
        WHERE (p_incluir_anuladas OR d.estado = 1)
          AND (p_id_cliente IS NULL OR d.id_cliente = p_id_cliente)
          AND (p_fecha_desde IS NULL OR d.fecha >= p_fecha_desde)
          AND (p_fecha_hasta IS NULL OR d.fecha <= p_fecha_hasta)
    ),
    filtradas AS (
        SELECT * FROM filas f
        WHERE COALESCE(TRIM(p_buscar), '') = ''
           OR gen_texto_coincide(f.codigo, p_buscar)
           OR gen_texto_coincide(f.comprobante, p_buscar)
           OR gen_texto_coincide(f.nombre_cliente, p_buscar)
    )
    SELECT
        (SELECT COUNT(*) FROM filtradas),
        COALESCE((
            SELECT json_agg(json_build_object(
                'id', x.id,
                'codigo', x.codigo,
                'fecha', x.fecha,
                'idComprobante', x.id_comprobante,
                'comprobante', x.comprobante,
                'idCliente', x.id_cliente,
                'nombreCliente', x.nombre_cliente,
                'monto', x.monto,
                'montoAplicadoDeuda', x.monto_aplicado_deuda,
                'montoReembolso', x.monto_reembolso,
                'montoGarantia', x.monto_garantia,
                'nombreMedioPago', x.nombre_medio_pago,
                'nombreMotivo', x.nombre_motivo,
                'estado', x.estado
            ) ORDER BY x.fecha DESC, x.id DESC)
            FROM (
                SELECT * FROM filtradas
                ORDER BY fecha DESC, id DESC
                LIMIT GREATEST(COALESCE(p_limite, 10), 1)
                OFFSET GREATEST(COALESCE(p_offset, 0), 0)
            ) x
        ), '[]'::JSON)
    INTO v_total, v_registros;

    RETURN json_build_object('registros', v_registros, 'total', v_total);
END;
$function$;
