-- Comprobante origen de una devolución con sus líneas, máximos devolvibles y situación de cada balón
DROP FUNCTION IF EXISTS public.ven_obtener_comprobante_para_devolucion (p_id_comprobante integer);

CREATE OR REPLACE FUNCTION public.ven_obtener_comprobante_para_devolucion (
  p_id_comprobante integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_c RECORD;
    v_saldo NUMERIC(12,2);
    v_devuelto NUMERIC(12,2);
    v_nc NUMERIC(12,2);
    v_lineas JSON;
    v_credito JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT c.id, c.serie, c.numero, c.fecha, c.id_cliente, c.id_almacen, c.id_sucursal,
           COALESCE(c.total_importe, 0) AS total_importe,
           tc.descripcion AS codigo_tipo, tc.nombre AS nombre_tipo,
           es.nombre AS estado_sunat, ed.nombre AS estado_documento,
           COALESCE(
               NULLIF(TRIM(cl.razon_social), ''),
               NULLIF(TRIM(CONCAT_WS(' ', cl.nombres, cl.apellido_paterno, cl.apellido_materno)), ''),
               ''
           ) AS nombre_cliente
    INTO v_c
    FROM ven_comprobante c
    INNER JOIN gen_lista_opciones tc ON tc.id = c.id_tipo_comprobante
    LEFT JOIN gen_lista_opciones es ON es.id = c.id_estado_sunat
    LEFT JOIN gen_lista_opciones ed ON ed.id = c.id_estado
    LEFT JOIN cli_clientes cl ON cl.id = c.id_cliente
    WHERE c.id = p_id_comprobante AND c.estado = 1;

    -- Basta con que la venta esté vigente: la boleta/factura no necesita estar aceptada por SUNAT
    -- (puede estar pendiente), pero no rechazada ni dada de baja.
    IF v_c.id IS NULL
       OR COALESCE(v_c.estado_documento, '') = 'ANULADO'
       OR v_c.codigo_tipo NOT IN ('01', '03', 'VSD')
       OR COALESCE(v_c.estado_sunat, '') IN ('RECHAZADO', 'BAJA', 'ANULADO')
    THEN
        RETURN json_build_object(
            'error', 'Solo se pueden devolver boletas, facturas o ventas sin documento vigentes (no rechazadas ni dadas de baja)',
            'registro', NULL
        );
    END IF;

    SELECT COALESCE(SUM(fin_redondear_monto(COALESCE(h.monto_saldo, 0))), 0)
    INTO v_saldo
    FROM fin_cuenta h
    WHERE h.estado = 1
      AND (
          (h.id_comprobante_venta = p_id_comprobante AND h.id_cuenta_padre IS NULL AND h.numero_cuotas_total IS NULL)
          OR h.id_cuenta_padre IN (
              SELECT fc.id FROM fin_cuenta fc
              WHERE fc.id_comprobante_venta = p_id_comprobante AND fc.estado = 1 AND fc.id_cuenta_padre IS NULL
          )
      );

    -- Crédito de la venta (cabeceras): lo abonado por el cliente excluye los ajustes
    -- automáticos (AJUSTE_NC, AJUSTE_DEVOLUCION), que no son dinero recibido.
    SELECT json_build_object(
        'esCredito', COUNT(fc.id) > 0,
        'montoCredito', COALESCE(SUM(fin_redondear_monto(fc.monto_pendiente)), 0),
        'montoAbonado', GREATEST(COALESCE(SUM(fin_redondear_monto(COALESCE(fc.monto_abonado, 0))), 0) - COALESCE((
            SELECT SUM(p.monto)
            FROM fin_pago p
            JOIN fin_cuenta pc ON pc.id = p.id_cuenta
            JOIN gen_lista_opciones mp ON mp.id = p.id_medio_pago
            WHERE p.estado = 1 AND UPPER(mp.nombre) LIKE 'AJUSTE%'
              AND (pc.id IN (SELECT x.id FROM fin_cuenta x WHERE x.id_comprobante_venta = p_id_comprobante AND x.estado = 1 AND x.id_cuenta_padre IS NULL)
                   OR pc.id_cuenta_padre IN (SELECT x.id FROM fin_cuenta x WHERE x.id_comprobante_venta = p_id_comprobante AND x.estado = 1 AND x.id_cuenta_padre IS NULL))
        ), 0), 0),
        'saldoPendiente', v_saldo
    )
    INTO v_credito
    FROM fin_cuenta fc
    JOIN gen_lista_opciones tc ON tc.id = fc.id_tipo_cuenta AND UPPER(tc.nombre) = 'COBRAR'
    WHERE fc.id_comprobante_venta = p_id_comprobante AND fc.estado = 1 AND fc.id_cuenta_padre IS NULL;

    SELECT COALESCE(SUM(d.monto), 0) INTO v_devuelto
    FROM ven_devolucion d
    WHERE d.id_comprobante = p_id_comprobante AND d.estado = 1;

    SELECT COALESCE(SUM(nc.total_importe), 0) INTO v_nc
    FROM ven_comprobante nc
    INNER JOIN gen_lista_opciones tc ON tc.id = nc.id_tipo_comprobante AND tc.descripcion = '07'
    LEFT JOIN gen_lista_opciones es ON es.id = nc.id_estado_sunat
    WHERE nc.id_comprobante_origen = p_id_comprobante
      AND nc.estado = 1
      AND COALESCE(es.nombre, '') NOT IN ('BAJA', 'RECHAZADO');

    -- Renovación de préstamo: el préstamo se enlaza a la venta (id_comprobante_venta) pero la
    -- línea no guarda el balón. Se empareja cada préstamo sin línea propia con una línea sin
    -- balón del mismo producto; si queda uno solo de cada lado, van juntos aunque el producto difiera.
    WITH prestamo_sin_linea AS (
        SELECT pd.id_balon, pd.id_producto,
               ROW_NUMBER() OVER (PARTITION BY pd.id_producto ORDER BY pd.id) AS n
        FROM bal_prestamo pr
        INNER JOIN bal_prestamo_detalle pd ON pd.id_prestamo = pr.id AND pd.estado = 1
        WHERE pr.estado = 1 AND pr.id_comprobante_venta = p_id_comprobante AND pd.id_balon IS NOT NULL
          AND NOT EXISTS (
              SELECT 1 FROM ven_comprobante_detalle x
              WHERE x.id_comprobante = p_id_comprobante AND x.estado = 1 AND x.id_balon = pd.id_balon
          )
    ),
    linea_sin_balon AS (
        SELECT x.id, x.id_producto,
               ROW_NUMBER() OVER (PARTITION BY x.id_producto ORDER BY x.item, x.id) AS n
        FROM ven_comprobante_detalle x
        WHERE x.id_comprobante = p_id_comprobante AND x.estado = 1 AND x.id_balon IS NULL
          AND NOT (COALESCE(x.descripcion, '') ~* 'garant[ií]a')
    ),
    renovacion AS (
        SELECT l.id AS id_detalle, s.id_balon
        FROM linea_sin_balon l
        INNER JOIN prestamo_sin_linea s ON s.id_producto = l.id_producto AND s.n = l.n
        UNION ALL
        SELECT l.id, s.id_balon
        FROM linea_sin_balon l CROSS JOIN prestamo_sin_linea s
        WHERE l.id_producto IS DISTINCT FROM s.id_producto
          AND (SELECT COUNT(*) FROM linea_sin_balon) = 1
          AND (SELECT COUNT(*) FROM prestamo_sin_linea) = 1
    ),
    base AS (
        SELECT
            d.id, d.item, d.id_producto, d.cantidad, d.precio_unitario, d.id_balon,
            COALESCE(NULLIF(TRIM(d.descripcion), ''), p.nombre) AS descripcion,
            -- Las líneas de gas suelen no guardar unidad: se usa la del producto.
            COALESCE(um.nombre, ump.nombre) AS nombre_unidad_medida,
            b.codigo_balon,
            eb.nombre AS estado_balon,
            ven_cantidad_devuelta_linea(d.id) AS devuelto_linea,
            ven_cantidad_nc_producto(p_id_comprobante, d.id_producto) AS nc_producto,
            ven_cantidad_devuelta_producto(p_id_comprobante, d.id_producto) AS devuelto_producto,
            (
                SELECT COALESCE(SUM(x.cantidad), 0)
                FROM ven_comprobante_detalle x
                WHERE x.id_comprobante = p_id_comprobante AND x.estado = 1 AND x.id_producto = d.id_producto
            ) AS vendido_producto,
            EXISTS (
                SELECT 1
                FROM ven_devolucion_detalle dd
                INNER JOIN ven_devolucion dv ON dv.id = dd.id_devolucion AND dv.estado = 1
                WHERE dd.id_comprobante_detalle = d.id AND dd.estado = 1 AND dd.devolver_balon
            ) AS balon_ya_devuelto,
            (
                SELECT pd.id
                FROM bal_prestamo pr
                INNER JOIN bal_prestamo_detalle pd ON pd.id_prestamo = pr.id AND pd.estado = 1
                WHERE pr.estado = 1 AND pr.id_comprobante_venta = p_id_comprobante
                  AND pd.id_balon = d.id_balon AND pd.fecha_devolucion IS NULL
                ORDER BY pd.id DESC
                LIMIT 1
            ) AS id_prestamo_detalle,
            EXISTS (
                SELECT 1
                FROM bal_prestamo pr
                INNER JOIN bal_prestamo_detalle pd ON pd.id_prestamo = pr.id AND pd.estado = 1
                WHERE pr.estado = 1 AND pr.id_comprobante_venta = p_id_comprobante
                  AND pd.id_balon = d.id_balon AND pd.fecha_devolucion IS NOT NULL
            ) AS prestamo_cerrado,
            -- El balón ya salió en una venta posterior: el ciclo de esta venta terminó.
            EXISTS (
                SELECT 1
                FROM ven_comprobante_detalle d2
                INNER JOIN ven_comprobante c2 ON c2.id = d2.id_comprobante AND c2.estado = 1
                LEFT JOIN gen_lista_opciones es2 ON es2.id = c2.id_estado_sunat
                WHERE d2.id_balon = d.id_balon AND d2.estado = 1 AND d2.id > d.id
                  AND d2.id_comprobante <> p_id_comprobante
                  AND COALESCE(es2.nombre, '') NOT IN ('BAJA', 'RECHAZADO')
                  AND NOT (COALESCE(d2.descripcion, '') ~* 'garant[ií]a')
            ) AS en_venta_posterior,
            (
                SELECT al.id FROM bal_alquiler al
                WHERE al.estado = 1 AND al.id_comprobante_venta = p_id_comprobante
                ORDER BY al.id DESC LIMIT 1
            ) AS id_alquiler,
            (
                SELECT bb.id
                FROM bal_baja_balon bb
                INNER JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja AND mb.nombre = 'VENDIDO'
                WHERE bb.estado = 1 AND bb.estado_aprobacion = 'APROBADA'
                  AND bb.id_balon = d.id_balon AND bb.id_comprobante_venta = p_id_comprobante
                ORDER BY bb.id DESC
                LIMIT 1
            ) AS id_baja_vendido
        FROM (
            SELECT d0.id, d0.item, d0.id_producto, d0.cantidad, d0.precio_unitario, d0.descripcion,
                   d0.id_unidad_medida, d0.id_comprobante, d0.estado,
                   COALESCE(d0.id_balon, (SELECT r.id_balon FROM renovacion r WHERE r.id_detalle = d0.id LIMIT 1)) AS id_balon
            FROM ven_comprobante_detalle d0
        ) d
        INNER JOIN pro_producto p ON p.id = d.id_producto
        LEFT JOIN gen_lista_opciones um ON um.id = d.id_unidad_medida
        LEFT JOIN gen_lista_opciones ump ON ump.id = p.id_unidad_medida
        LEFT JOIN bal_balon b ON b.id = d.id_balon
        LEFT JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
        WHERE d.id_comprobante = p_id_comprobante
          AND d.estado = 1
          AND NOT (COALESCE(d.descripcion, '') ~* 'garant[ií]a')
    ),
    calc AS (
        SELECT
            base.*,
            CASE
                WHEN id_balon IS NULL THEN NULL
                WHEN balon_ya_devuelto THEN 'DEVUELTO'
                WHEN en_venta_posterior THEN 'RETORNADO'
                WHEN estado_balon IN ('PENDIENTE_ENVIO', 'EN_TRANSITO') THEN 'NO_ENTREGADO'
                WHEN id_prestamo_detalle IS NOT NULL THEN 'PRESTAMO'
                WHEN estado_balon = 'ALQUILADO' AND id_alquiler IS NOT NULL THEN 'ALQUILER'
                WHEN id_baja_vendido IS NOT NULL AND estado_balon = 'DADO_DE_BAJA' THEN 'VENDIDO'
                -- Volvió a la empresa (préstamo cerrado o ya está en almacén/recarga): ciclo cerrado.
                WHEN prestamo_cerrado THEN 'RETORNADO'
                WHEN estado_balon IN ('DISPONIBLE', 'DEVUELTO', 'EN_RECARGA_EXTERNA', 'EN_MANTENIMIENTO', 'EN_RUTA_LIMA')
                    THEN 'RETORNADO'
                ELSE 'NO_DISPONIBLE'
            END AS situacion_balon,
            GREATEST(
                LEAST(
                    cantidad - devuelto_linea,
                    vendido_producto - nc_producto - devuelto_producto
                ),
                0
            ) AS cantidad_max
        FROM base
    )
    SELECT COALESCE(json_agg(json_build_object(
        'idComprobanteDetalle', id,
        'item', item,
        'idProducto', id_producto,
        'descripcion', descripcion,
        'nombreUnidadMedida', nombre_unidad_medida,
        'idBalon', id_balon,
        'codigoBalon', codigo_balon,
        'situacionBalon', situacion_balon,
        'puedeDevolverBalon', situacion_balon IN ('PRESTAMO', 'ALQUILER', 'VENDIDO'),
        'cantidadVendida', cantidad,
        'cantidadNcPrevia', nc_producto,
        'cantidadDevueltaPrevia', devuelto_linea,
        -- Sin gas devolvible si el balón aún no se entregó (NC o anular la salida)
        -- o si ya retornó a la empresa (el ciclo de la venta terminó).
        'cantidadMax', CASE WHEN situacion_balon IN ('NO_ENTREGADO', 'RETORNADO') THEN 0 ELSE cantidad_max END,
        'precioUnitario', precio_unitario,
        -- Garantía con saldo del balón prestado: se puede devolver junto con el balón.
        'garantia', CASE WHEN situacion_balon = 'PRESTAMO' THEN (
            SELECT json_build_object('id', g.id, 'saldo', fin_redondear_monto(g.monto_saldo))
            FROM ven_garantia g
            WHERE g.estado = 1 AND g.id_prestamo_detalle = calc.id_prestamo_detalle AND g.monto_saldo > 0.005
            ORDER BY g.id DESC
            LIMIT 1
        ) END
    ) ORDER BY item, id), '[]'::JSON)
    INTO v_lineas
    FROM calc;

    RETURN json_build_object(
        'error', NULL,
        'registro', json_build_object(
            'comprobante', json_build_object(
                'id', v_c.id,
                'serie', v_c.serie,
                'numero', v_c.numero,
                'fecha', v_c.fecha,
                'codigoTipo', v_c.codigo_tipo,
                'nombreTipo', v_c.nombre_tipo,
                'idCliente', v_c.id_cliente,
                'nombreCliente', v_c.nombre_cliente,
                'idAlmacen', v_c.id_almacen,
                'idSucursal', v_c.id_sucursal,
                'totalImporte', v_c.total_importe,
                'saldoPendiente', v_saldo,
                'montoDevuelto', v_devuelto,
                'montoNc', v_nc,
                'montoDevolvibleMax', GREATEST(fin_redondear_monto(v_c.total_importe - v_devuelto - v_nc), 0)
            ),
            'credito', v_credito,
            'lineas', v_lineas,
            'motivos', COALESCE((
                SELECT json_agg(json_build_object('id', lo.id, 'nombre', lo.nombre, 'descripcion', lo.descripcion) ORDER BY lo.id)
                FROM gen_lista_opciones lo
                JOIN gen_lista l ON l.id = lo.id_lista AND l.nombre = 'MotivoDevolucion'
                WHERE lo.estado = 1
            ), '[]'::JSON)
        )
    );
END;
$function$;
