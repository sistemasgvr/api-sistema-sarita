-- Detalle de cuenta (Finanzas): auditoría y pagos eliminados.
--  * fin_obtener_cuenta devuelve quién creó/modificó la cuenta y cuándo
--    (nombre_usuario_creacion, fecha_creacion, nombre_usuario_modificacion, fecha_modificacion).
--  * Cada pago activo trae usuarioRegistro.
--  * Nuevo arreglo pagos_eliminados (estado = 0) con quién lo registró y quién lo eliminó.
--  * El arreglo pagos sigue igual (solo activos): no afecta a Compras ni a otros consumidores.
-- Solo reemplaza una función (misma firma). Idempotente.
BEGIN;

-- Obtiene cuenta por id
DROP FUNCTION IF EXISTS public.fin_obtener_cuenta (p_id integer, p_tipo character varying);

CREATE OR REPLACE FUNCTION public.fin_obtener_cuenta (
  p_id integer,
  p_tipo character varying DEFAULT NULL::character varying
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_registro JSON;
    v_id_tipo  INT;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_tipo IS NOT NULL THEN
        SELECT glo.id INTO v_id_tipo
        FROM gen_lista_opciones glo
        JOIN gen_lista gl ON gl.id = glo.id_lista
        WHERE gl.nombre = 'TipoCuentaFinanciera'
          AND glo.nombre = UPPER(p_tipo)
        LIMIT 1;
    END IF;

    SELECT row_to_json(t) INTO v_registro
    FROM (
        SELECT
            fc.id,
            fc.id_tipo_cuenta,
            tcu.nombre AS tipo,
            fc.id_tercero,
            fc.tercero_nombre,
            COALESCE(
                NULLIF(TRIM(ter.razon_social), ''),
                NULLIF(TRIM(CONCAT_WS(' ', ter.nombres, ter.apellido_paterno, ter.apellido_materno)), ''),
                fc.tercero_nombre,
                'Tercero #' || fc.id
            ) AS tercero,
            ter.numero_documento AS documento_tercero,
            fc.id_comprobante_venta,
            fc.id_comprobante_compra,
            fc.id_cuenta_padre,
            fc.numero_cuota,
            fc.numero_cuotas_total,
            fc.descripcion,
            fc.id_banco,
            ban.nombre AS banco,
            fc.tasa_interes,
            fc.numero_comprobante,
            COALESCE(
                NULLIF(CONCAT_WS('-', vc.serie, vc.numero), '-'),
                NULLIF(CONCAT_WS('-', cc.serie, cc.numero), '-'),
                fc.numero_comprobante
            ) AS comprobante,
            fc.fecha_emision,
            fc.fecha_vencimiento,
            fin_redondear_monto(fc.monto_pendiente) AS monto_pendiente,
            fin_redondear_monto(COALESCE(fc.monto_abonado, 0)) AS monto_abonado,
            fin_redondear_monto(COALESCE(fc.monto_saldo, fc.monto_pendiente - COALESCE(fc.monto_abonado, 0))) AS saldo,
            fin_estado_cuenta_calculado(
                COALESCE(fc.monto_saldo, fc.monto_pendiente - COALESCE(fc.monto_abonado, 0)),
                COALESCE(fc.monto_abonado, 0),
                fc.fecha_vencimiento
            ) AS estado_calculado,
            fc.observacion,
            -- Auditoría de la cuenta
            uc.nombre AS nombre_usuario_creacion,
            fc.fecha_creacion,
            um.nombre AS nombre_usuario_modificacion,
            fc.fecha_modificacion,
            (
                SELECT COALESCE(json_agg(
                    json_build_object(
                        'id', h.id,
                        'numeroCuota', h.numero_cuota,
                        'fechaVencimiento', h.fecha_vencimiento,
                        'montoPendiente', fin_redondear_monto(h.monto_pendiente),
                        'montoAbonado', fin_redondear_monto(COALESCE(h.monto_abonado, 0)),
                        'saldo', fin_redondear_monto(COALESCE(h.monto_saldo, h.monto_pendiente - COALESCE(h.monto_abonado, 0))),
                        'estadoCalculado',
                        fin_estado_cuenta_calculado(
                            COALESCE(h.monto_saldo, h.monto_pendiente - COALESCE(h.monto_abonado, 0)),
                            COALESCE(h.monto_abonado, 0),
                            h.fecha_vencimiento
                        )
                    ) ORDER BY h.numero_cuota
                ), '[]'::json)
                FROM fin_cuenta h
                WHERE h.id_cuenta_padre = fc.id AND h.estado = 1
            ) AS cuotas,
            COALESCE((
                SELECT json_agg(
                    json_build_object(
                        'id', p.id,
                        'fechaPago', p.fecha_pago,
                        'monto', p.monto,
                        'idMedioPago', p.id_medio_pago,
                        'medioPago', mp.nombre,
                        'idCuentaBancaria', p.id_cuenta_bancaria,
                        'numeroOperacion', p.numero_operacion,
                        'referencia', p.referencia,
                        'observacion', p.observacion,
                        'fechaCreacion', p.fecha_creacion,
                        'usuarioRegistro', upc.nombre
                    )
                    ORDER BY p.fecha_pago DESC, p.id DESC
                )
                FROM fin_pago p
                LEFT JOIN gen_lista_opciones mp ON mp.id = p.id_medio_pago
                LEFT JOIN auth_usuarios upc ON upc.id = p.id_usuario_creacion
                WHERE p.id_cuenta = fc.id AND p.estado = 1
            ), '[]'::json) AS pagos,
            -- Pagos eliminados: quedan visibles para auditoría (quién y cuándo).
            COALESCE((
                SELECT json_agg(
                    json_build_object(
                        'id', p.id,
                        'fechaPago', p.fecha_pago,
                        'monto', p.monto,
                        'medioPago', mp.nombre,
                        'numeroOperacion', p.numero_operacion,
                        'referencia', p.referencia,
                        'observacion', p.observacion,
                        'fechaCreacion', p.fecha_creacion,
                        'usuarioRegistro', upc.nombre,
                        'fechaEliminacion', p.fecha_modificacion,
                        'usuarioEliminacion', upm.nombre
                    )
                    ORDER BY p.fecha_modificacion DESC, p.id DESC
                )
                FROM fin_pago p
                LEFT JOIN gen_lista_opciones mp ON mp.id = p.id_medio_pago
                LEFT JOIN auth_usuarios upc ON upc.id = p.id_usuario_creacion
                LEFT JOIN auth_usuarios upm ON upm.id = p.id_usuario_modificacion
                WHERE p.id_cuenta = fc.id AND p.estado = 0
            ), '[]'::json) AS pagos_eliminados
        FROM fin_cuenta fc
        LEFT JOIN auth_usuarios uc ON uc.id = fc.id_usuario_creacion
        LEFT JOIN auth_usuarios um ON um.id = fc.id_usuario_modificacion
        JOIN gen_lista_opciones tcu ON tcu.id = fc.id_tipo_cuenta
        LEFT JOIN cli_clientes ter ON ter.id = fc.id_tercero
        LEFT JOIN gen_lista_opciones ban ON ban.id = fc.id_banco
        LEFT JOIN ven_comprobante vc ON vc.id = fc.id_comprobante_venta
        LEFT JOIN com_comprobante_compra cc ON cc.id = fc.id_comprobante_compra
        WHERE fc.id = p_id
          AND fc.estado = 1
          AND (v_id_tipo IS NULL OR fc.id_tipo_cuenta = v_id_tipo)
    ) t;

    RETURN json_build_object('registro', v_registro);
END;
$function$;

COMMIT;
