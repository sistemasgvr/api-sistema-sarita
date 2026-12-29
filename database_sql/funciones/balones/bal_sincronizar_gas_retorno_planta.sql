-- Ajusta el gas ingresado por una recarga en planta externa a lo que corresponde según los cilindros
-- que llegaron y las compras que los cubren:
--   · con comprobante: lo facturado, en proporción a los cilindros cubiertos que ya llegaron;
--   · sin comprobante (o con uno que aún no tiene líneas de gas): lo declarado en la guía repartido por
--     capacidad o, si la guía no declara ese gas, la capacidad del cilindro;
--   · con cantidad anotada al llegar sin comprobante (cantidad_gas_llegada): esa cantidad, y no cambia
--     más. La compra que lo cubra después solo se asocia: lo suyo se descuenta de lo facturado.
-- Solo toca los movimientos que cambian. Registra lo nuevo antes de revertir lo anterior, para que un gas
-- ya vendido no bloquee el ajuste cuando el saldo final alcanza.
DROP FUNCTION IF EXISTS public.bal_sincronizar_gas_retorno_planta (
  p_id_doc_salida integer,
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.bal_sincronizar_gas_retorno_planta (
  p_id_doc_salida integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_proveedor INTEGER;
    v_altas JSONB;
    v_bajas INTEGER[];
    v_alta RECORD;
    v_baja RECORD;
    v_mov JSON;
    v_faltantes TEXT;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT d.id_proveedor INTO v_id_proveedor
    FROM doc_salida d
    WHERE d.id = p_id_doc_salida AND d.estado = 1
    FOR UPDATE OF d;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'La orden de recarga en planta externa #% no existe o está anulada', p_id_doc_salida;
    END IF;

    WITH compras AS (
        SELECT c.id, c.estado
        FROM com_comprobante_compra c
        WHERE c.id_doc_salida = p_id_doc_salida
    ),
    lineas_compra AS (
        SELECT cd.id_comprobante, cd.id, cd.id_producto,
               inv_convertir_a_unidad_producto(cd.id_producto, cd.cantidad, cd.id_unidad_medida) AS cantidad
        FROM compras c
        JOIN com_comprobante_compra_detalle cd ON cd.id_comprobante = c.id AND cd.estado = 1 AND cd.cantidad > 0
        JOIN pro_producto p ON p.id = cd.id_producto AND COALESCE(p.es_gas, FALSE)
        WHERE c.estado = 1
    ),
    cilindros AS (
        SELECT c.id_detalle, c.id_producto_gas, c.id_almacen_llegada,
               (c.llego AND NOT c.por_recojo) AS llego,
               bal_peso_recarga_balon(c.id_balon) AS capacidad,
               CASE WHEN dd.cantidad_gas_llegada IS NOT NULL
                    THEN inv_convertir_a_unidad_producto(c.id_producto_gas, dd.cantidad_gas_llegada, tb.id_unidad_medida)
               END AS anotado,
               -- Sin líneas de gas en la compra no hay cantidad facturada: sigue como provisional.
               CASE WHEN EXISTS (SELECT 1 FROM lineas_compra lc WHERE lc.id_comprobante = c.id_comprobante_compra)
                    THEN c.id_comprobante_compra END AS id_compra
        FROM bal_cilindros_recarga_planta(p_id_doc_salida) c
        JOIN doc_salida_detalle dd ON dd.id = c.id_detalle
        JOIN bal_balon b ON b.id = c.id_balon
        LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
    ),
    lineas_guia AS (
        SELECT dd.id, dd.id_producto,
               inv_convertir_a_unidad_producto(dd.id_producto, dd.cantidad, dd.id_unidad_medida) AS cantidad,
               COALESCE(p.es_gas, FALSE) AS es_gas
        FROM doc_salida_detalle dd
        JOIN pro_producto p ON p.id = dd.id_producto
        WHERE dd.id_doc_salida = p_id_doc_salida
          AND dd.estado = 1
          AND dd.id_producto IS NOT NULL
          AND dd.id_balon IS NULL
          AND dd.cantidad > 0
    ),
    -- Lo facturado que aún debe ingresar: descuenta lo anotado al llegar los cilindros de esa compra.
    por_ingresar AS (
        SELECT x.id_comprobante, x.id, x.id_producto,
               GREATEST(x.cantidad - GREATEST(x.anotado - x.previo, 0), 0) AS cantidad
        FROM (
            SELECT lc.*,
                   COALESCE(SUM(lc.cantidad) OVER (
                       PARTITION BY lc.id_comprobante, lc.id_producto ORDER BY lc.id
                       ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                   ), 0) AS previo,
                   COALESCE((
                       SELECT SUM(c.anotado) FROM cilindros c
                       WHERE c.id_compra = lc.id_comprobante AND c.id_producto_gas = lc.id_producto
                   ), 0) AS anotado
            FROM lineas_compra lc
        ) x
    ),
    -- Cilindros entre los que se reparte cada línea: los que cargan ese gas; si ninguno, todos.
    grupo_compra AS (
        SELECT lc.*, c.id_almacen_llegada, c.llego,
               CASE WHEN BOOL_AND(c.capacidad IS NOT NULL) OVER w THEN c.capacidad ELSE 1 END AS peso
        FROM por_ingresar lc
        JOIN cilindros c
          ON c.id_compra = lc.id_comprobante
         AND (
             (c.id_producto_gas = lc.id_producto AND c.anotado IS NULL)
             OR NOT EXISTS (
                 SELECT 1 FROM cilindros x
                 WHERE x.id_compra = lc.id_comprobante AND x.id_producto_gas = lc.id_producto
             )
         )
        WINDOW w AS (PARTITION BY lc.id)
    ),
    grupo_guia AS (
        SELECT lg.*, c.id_detalle, c.id_almacen_llegada,
               (c.llego AND CASE WHEN c.anotado IS NULL THEN c.id_compra IS NULL ELSE NOT lg.es_gas END) AS llego,
               CASE WHEN BOOL_AND(c.capacidad IS NOT NULL) OVER w THEN c.capacidad ELSE 1 END AS peso
        FROM lineas_guia lg
        JOIN cilindros c
          ON c.id_producto_gas = lg.id_producto
          OR NOT EXISTS (SELECT 1 FROM cilindros x WHERE x.id_producto_gas = lg.id_producto)
        WINDOW w AS (PARTITION BY lg.id)
    ),
    esperado AS (
        SELECT 'COMPRA' AS tipo_doc, g.id_comprobante AS id_doc, g.id AS id_detalle, g.id_producto,
               g.id_almacen_llegada AS id_almacen,
               ROUND(g.cantidad * SUM(g.peso) / (SELECT SUM(t.peso) FROM grupo_compra t WHERE t.id = g.id), 4) AS cantidad
        FROM grupo_compra g
        WHERE g.llego
        GROUP BY g.id_comprobante, g.id, g.id_producto, g.id_almacen_llegada, g.cantidad
        UNION ALL
        SELECT 'ORDEN_SALIDA', p_id_doc_salida, g.id, g.id_producto, g.id_almacen_llegada,
               ROUND(g.cantidad * SUM(g.peso) / (SELECT SUM(t.peso) FROM grupo_guia t WHERE t.id = g.id), 4)
        FROM grupo_guia g
        WHERE g.llego
        GROUP BY g.id, g.id_producto, g.id_almacen_llegada, g.cantidad
        UNION ALL
        SELECT 'ORDEN_SALIDA', p_id_doc_salida, c.id_detalle, c.id_producto_gas, c.id_almacen_llegada,
               ROUND(COALESCE(c.anotado, c.capacidad), 4)
        FROM cilindros c
        WHERE c.llego
          AND c.id_producto_gas IS NOT NULL
          AND (
              c.anotado IS NOT NULL
              OR (
                  c.id_compra IS NULL
                  AND c.capacidad IS NOT NULL
                  AND NOT EXISTS (SELECT 1 FROM grupo_guia g WHERE g.id_detalle = c.id_detalle)
              )
          )
    ),
    actual AS (
        SELECT m.id, td.nombre AS tipo_doc, m.id_documento_origen AS id_doc, m.id_documento_detalle AS id_detalle,
               m.id_producto, m.id_almacen_origen AS id_almacen, m.cantidad,
               ROW_NUMBER() OVER (
                   PARTITION BY td.nombre, m.id_documento_origen, m.id_documento_detalle, m.id_producto, m.id_almacen_origen
                   ORDER BY m.id
               ) AS n
        FROM inv_movimiento m
        JOIN gen_lista_opciones tm ON tm.id = m.id_tipo_movimiento AND tm.nombre = 'ENTRADA_PLANTA_EXTERNA'
        JOIN gen_lista_opciones td ON td.id = m.id_tipo_documento_origen
        WHERE m.estado = 1
          AND m.naturaleza = 'PRODUCTO'
          AND (
              (td.nombre = 'ORDEN_SALIDA' AND m.id_documento_origen = p_id_doc_salida)
              OR (td.nombre = 'COMPRA' AND m.id_documento_origen IN (SELECT c.id FROM compras c))
          )
    ),
    cruce AS (
        SELECT a.id AS id_mov, e.*,
               (a.id IS NOT NULL AND e.tipo_doc IS NOT NULL AND a.cantidad = e.cantidad) AS igual
        FROM (SELECT * FROM esperado WHERE cantidad > 0) e
        FULL JOIN actual a
          ON a.n = 1
         AND a.tipo_doc = e.tipo_doc
         AND a.id_doc = e.id_doc
         AND a.id_detalle = e.id_detalle
         AND a.id_producto = e.id_producto
         AND a.id_almacen = e.id_almacen
    )
    SELECT
        jsonb_agg(jsonb_build_object(
            'tipo_doc', x.tipo_doc, 'id_doc', x.id_doc, 'id_detalle', x.id_detalle,
            'id_producto', x.id_producto, 'id_almacen', x.id_almacen, 'cantidad', x.cantidad
        ) ORDER BY x.tipo_doc, x.id_detalle) FILTER (WHERE x.tipo_doc IS NOT NULL AND NOT x.igual),
        array_agg(x.id_mov) FILTER (WHERE x.id_mov IS NOT NULL AND NOT x.igual)
    INTO v_altas, v_bajas
    FROM cruce x;

    FOR v_alta IN
        SELECT * FROM jsonb_to_recordset(COALESCE(v_altas, '[]'::JSONB)) AS a(
            tipo_doc text, id_doc integer, id_detalle integer, id_producto integer, id_almacen integer, cantidad numeric
        )
    LOOP
        v_mov := inv_registrar_movimiento(
            p_naturaleza                   => 'PRODUCTO',
            p_codigo_tipo_movimiento       => 'ENTRADA_PLANTA_EXTERNA',
            p_fecha                        => LOCALTIMESTAMP,
            p_id_producto                  => v_alta.id_producto,
            p_cantidad                     => v_alta.cantidad,
            p_id_almacen_origen            => v_alta.id_almacen,
            p_id_cliente                   => v_id_proveedor,
            p_codigo_tipo_documento_origen => v_alta.tipo_doc,
            p_id_documento_origen          => v_alta.id_doc,
            p_glosa                        => CASE
                WHEN v_alta.tipo_doc = 'COMPRA' THEN format(
                    'Entrada de gas por recarga en planta externa (compra #%s, orden #%s)', v_alta.id_doc, p_id_doc_salida)
                ELSE format('Entrada de gas por recarga en planta externa (orden #%s)', p_id_doc_salida)
            END,
            p_id_usuario_auditoria         => p_id_usuario_auditoria,
            -- El movimiento anterior de la misma línea sigue vigente hasta el paso siguiente.
            p_forzar                       => TRUE,
            p_id_documento_detalle         => v_alta.id_detalle
        );

        IF v_mov->>'error' IS NOT NULL THEN
            RAISE EXCEPTION 'No se pudo registrar la entrada de gas del producto % (orden #%): %',
                v_alta.id_producto, p_id_doc_salida, v_mov->>'error';
        END IF;
    END LOOP;

    IF v_bajas IS NOT NULL THEN
        SELECT string_agg(
                   format('%s en %s: faltan %s', p.nombre, al.nombre, TRIM_SCALE(q.quitar - COALESCE(s.stock, 0))),
                   '; ' ORDER BY p.nombre
               )
        INTO v_faltantes
        FROM (
            SELECT m.id_producto, m.id_almacen_origen AS id_almacen, SUM(m.cantidad) AS quitar
            FROM inv_movimiento m
            WHERE m.id = ANY (v_bajas) AND m.stock_nuevo IS NOT NULL
            GROUP BY m.id_producto, m.id_almacen_origen
        ) q
        JOIN pro_producto p ON p.id = q.id_producto
        LEFT JOIN gen_almacen al ON al.id = q.id_almacen
        LEFT JOIN pro_stock s ON s.id_producto = q.id_producto AND s.id_almacen = q.id_almacen AND s.estado = 1
        WHERE COALESCE(s.stock, 0) < q.quitar;

        IF v_faltantes IS NOT NULL THEN
            RAISE EXCEPTION 'No se puede ajustar el gas de la recarga: el stock ya fue usado y quedaría en negativo (%)', v_faltantes;
        END IF;

        FOR v_baja IN SELECT * FROM inv_movimiento WHERE id = ANY (v_bajas) FOR UPDATE LOOP
            IF v_baja.stock_nuevo IS NOT NULL THEN
                UPDATE pro_stock
                SET stock = stock - v_baja.cantidad,
                    id_usuario_modificacion = p_id_usuario_auditoria,
                    fecha_modificacion = NOW()
                WHERE id_producto = v_baja.id_producto
                  AND id_almacen = v_baja.id_almacen_origen
                  AND estado = 1;
            END IF;

            UPDATE inv_movimiento
            SET estado = 0, id_usuario_modificacion = p_id_usuario_auditoria, fecha_modificacion = NOW()
            WHERE id = v_baja.id;
        END LOOP;
    END IF;

    RETURN json_build_object(
        'error', NULL,
        'registro', json_build_object(
            'registrados', COALESCE(jsonb_array_length(v_altas), 0),
            'revertidos', COALESCE(cardinality(v_bajas), 0)
        )
    );
END;
$function$;
