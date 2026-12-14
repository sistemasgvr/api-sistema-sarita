-- Detalle de una devolución con sus líneas y movimientos de inventario
DROP FUNCTION IF EXISTS public.ven_obtener_devolucion (p_id integer);

CREATE OR REPLACE FUNCTION public.ven_obtener_devolucion (p_id integer) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_registro JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT json_build_object(
        'id', d.id,
        'codigo', d.codigo,
        'fecha', d.fecha,
        'idComprobante', d.id_comprobante,
        'comprobante', c.serie || '-' || c.numero,
        'codigoTipoComprobante', tc.descripcion,
        'idCliente', d.id_cliente,
        'nombreCliente', COALESCE(
            NULLIF(TRIM(cl.razon_social), ''),
            NULLIF(TRIM(CONCAT_WS(' ', cl.nombres, cl.apellido_paterno, cl.apellido_materno)), ''),
            ''
        ),
        'idSucursal', d.id_sucursal,
        'idAlmacen', d.id_almacen,
        'nombreAlmacen', al.nombre,
        'monto', d.monto,
        'montoAplicadoDeuda', d.monto_aplicado_deuda,
        'montoReembolso', d.monto_reembolso,
        'montoGarantia', d.monto_garantia,
        'idMedioPago', d.id_medio_pago,
        'nombreMedioPago', mp.nombre,
        'idCuentaBancaria', d.id_cuenta_bancaria,
        'numeroOperacion', d.numero_operacion,
        'idMotivo', d.id_motivo,
        'nombreMotivo', mo.descripcion,
        'observacion', d.observacion,
        'idCajaGasto', d.id_caja_gasto,
        'estado', d.estado,
        'motivoAnulacion', d.motivo_anulacion,
        'fechaAnulacion', d.fecha_anulacion,
        'fechaCreacion', d.fecha_creacion,
        'detalles', COALESCE((
            SELECT json_agg(json_build_object(
                'id', dd.id,
                'idComprobanteDetalle', dd.id_comprobante_detalle,
                'idProducto', dd.id_producto,
                'descripcion', COALESCE(NULLIF(TRIM(cd.descripcion), ''), p.nombre),
                'idBalon', dd.id_balon,
                'codigoBalon', b.codigo_balon,
                'devolverBalon', dd.devolver_balon,
                'situacionBalon', dd.situacion_balon,
                'cantidad', dd.cantidad,
                'precioUnitario', dd.precio_unitario,
                'importe', dd.importe,
                'montoGarantia', COALESCE((dd.datos_reversion->'garantia'->>'monto')::NUMERIC, 0)
            ) ORDER BY cd.item, dd.id)
            FROM ven_devolucion_detalle dd
            JOIN ven_comprobante_detalle cd ON cd.id = dd.id_comprobante_detalle
            JOIN pro_producto p ON p.id = dd.id_producto
            LEFT JOIN bal_balon b ON b.id = dd.id_balon
            WHERE dd.id_devolucion = d.id AND dd.estado = 1
        ), '[]'::JSON),
        'movimientos', COALESCE((
            SELECT json_agg(json_build_object(
                'id', m.id,
                'fecha', m.fecha,
                'tipo', tm.nombre,
                'naturaleza', m.naturaleza,
                'producto', p.nombre,
                'codigoBalon', b.codigo_balon,
                'cantidad', m.cantidad,
                'estado', m.estado
            ) ORDER BY m.id)
            FROM inv_movimiento m
            JOIN gen_lista_opciones tm ON tm.id = m.id_tipo_movimiento
            LEFT JOIN pro_producto p ON p.id = m.id_producto
            LEFT JOIN bal_balon b ON b.id = m.id_balon
            WHERE m.id_documento_origen = d.id
              AND m.id_tipo_documento_origen = (
                  SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
                  WHERE l.nombre = 'TipoDocumentoRef' AND lo.nombre = 'DEVOLUCION_VENTA' LIMIT 1
              )
        ), '[]'::JSON)
    )
    INTO v_registro
    FROM ven_devolucion d
    JOIN ven_comprobante c ON c.id = d.id_comprobante
    JOIN gen_lista_opciones tc ON tc.id = c.id_tipo_comprobante
    LEFT JOIN cli_clientes cl ON cl.id = d.id_cliente
    LEFT JOIN gen_almacen al ON al.id = d.id_almacen
    LEFT JOIN gen_lista_opciones mp ON mp.id = d.id_medio_pago
    LEFT JOIN gen_lista_opciones mo ON mo.id = d.id_motivo
    WHERE d.id = p_id;

    IF v_registro IS NULL THEN
        RETURN json_build_object('error', 'La devolución no existe', 'registro', NULL);
    END IF;

    RETURN json_build_object('error', NULL, 'registro', v_registro);
END;
$function$;
