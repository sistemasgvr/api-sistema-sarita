-- Recarga en planta externa: una guía admite varias compras, los cilindros ingresan por partes y cada
-- uno indica qué comprobante lo cubre. El gas se ajusta a lo que llegó y a lo facturado.
-- Respaldar la base antes de aplicarlo y publicar junto con la API y el admin. Idempotente.
-- Incluye gen_nombre_comprobante y com_describir_compra (sin cambios) para no depender de
-- 20261123_caja_textos_automaticos en las bases donde aún no se aplicó.
-- No modifica stock ni movimientos: solo agrega columnas, funciones y los datos por cilindro de las
-- guías que ya tenían compra o ingreso.
BEGIN;

ALTER TABLE public.doc_salida_detalle
ADD COLUMN IF NOT EXISTS id_comprobante_compra integer,
ADD COLUMN IF NOT EXISTS fecha_llegada date,
ADD COLUMN IF NOT EXISTS id_almacen_llegada integer,
ADD COLUMN IF NOT EXISTS serie_guia_ingreso character varying(10),
ADD COLUMN IF NOT EXISTS numero_guia_ingreso character varying(15),
ADD COLUMN IF NOT EXISTS cantidad_gas_llegada numeric(12, 4);

DO $m$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.doc_salida_detalle'::regclass AND conname = 'doc_salida_detalle_id_comprobante_compra_fkey') THEN
    ALTER TABLE ONLY public.doc_salida_detalle
    ADD CONSTRAINT doc_salida_detalle_id_comprobante_compra_fkey FOREIGN KEY (id_comprobante_compra) REFERENCES public.com_comprobante_compra (id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.doc_salida_detalle'::regclass AND conname = 'doc_salida_detalle_id_almacen_llegada_fkey') THEN
    ALTER TABLE ONLY public.doc_salida_detalle
    ADD CONSTRAINT doc_salida_detalle_id_almacen_llegada_fkey FOREIGN KEY (id_almacen_llegada) REFERENCES public.gen_almacen (id);
  END IF;
END
$m$;

CREATE INDEX IF NOT EXISTS idx_doc_salida_detalle_compra ON public.doc_salida_detalle USING btree (id_comprobante_compra)
WHERE
  (id_comprobante_compra IS NOT NULL);

-- Reparto sin terminar (ni realizado ni cancelado) de una orden de salida; sin filas = no tiene.
-- aviso = motivo por el que la guía aún no admite compras ni ingresos.
DROP FUNCTION IF EXISTS public.age_reparto_activo_orden (p_id_doc_salida integer);

CREATE OR REPLACE FUNCTION public.age_reparto_activo_orden (p_id_doc_salida integer) RETURNS TABLE (id integer, nombre_estado text, aviso text) LANGUAGE sql STABLE AS $function$
    SELECT a.id,
           UPPER(TRIM(COALESCE(ea.nombre, 'PENDIENTE'))),
           format('La guía de recarga %s tiene el reparto #%s activo (%s). Termínalo', ds.numero, a.id,
                  LOWER(REPLACE(TRIM(COALESCE(ea.nombre, 'PENDIENTE')), '_', ' ')))
    FROM age_actividad a
    JOIN doc_salida ds ON ds.id = a.id_doc_salida
    JOIN gen_lista_opciones ta ON ta.id = a.id_tipo_actividad
    LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
    WHERE a.id_doc_salida = p_id_doc_salida
      AND a.estado = 1
      AND UPPER(TRIM(ta.nombre)) = 'REPARTO'
      AND COALESCE(UPPER(TRIM(ea.nombre)), '') NOT IN ('REALIZADA', 'CANCELADA', 'CANCELADO')
    ORDER BY a.id DESC
    LIMIT 1;
$function$;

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

-- Capacidad del cilindro en la unidad de su gas, para repartir el gas de una recarga.
-- NULL si no tiene capacidad o su unidad no se puede convertir (el reparto usa partes iguales).
DROP FUNCTION IF EXISTS public.bal_peso_recarga_balon (p_id_balon integer);

CREATE OR REPLACE FUNCTION public.bal_peso_recarga_balon (p_id_balon integer) RETURNS numeric LANGUAGE plpgsql STABLE AS $function$
BEGIN
    RETURN NULLIF(GREATEST(COALESCE(bal_capacidad_balon_en_unidad_gas(p_id_balon), 0), 0), 0);
EXCEPTION WHEN raise_exception THEN
    RETURN NULL;
END;
$function$;

-- Situación de cada cilindro de una guía de recarga en planta externa: si llegó y qué compra lo cubre.
-- Única fuente de esa regla. Que llegó lo prueba su movimiento de inventario: el ingreso registrado
-- en la guía o, en guías antiguas, el recojo (por_recojo). Una compra anulada no cubre nada.
DROP FUNCTION IF EXISTS public.bal_cilindros_recarga_planta (p_id_doc_salida integer);

CREATE OR REPLACE FUNCTION public.bal_cilindros_recarga_planta (p_id_doc_salida integer) RETURNS TABLE (
  id_detalle integer,
  item integer,
  id_balon integer,
  id_producto_gas integer,
  llego boolean,
  por_recojo boolean,
  fecha_llegada date,
  id_almacen_llegada integer,
  id_comprobante_compra integer
) LANGUAGE sql STABLE AS $function$
    SELECT
        dd.id,
        dd.item,
        dd.id_balon,
        COALESCE(b.id_producto_gas, tb.id_gas),
        mov.planta OR mov.recojo,
        mov.recojo AND NOT mov.planta,
        CASE WHEN mov.planta OR mov.recojo THEN COALESCE(dd.fecha_llegada, d.fecha_llegada_almacen) END,
        CASE WHEN mov.planta OR mov.recojo
             THEN COALESCE(dd.id_almacen_llegada, d.id_almacen_retorno, d.id_almacen) END,
        c.id
    FROM doc_salida_detalle dd
    JOIN doc_salida d ON d.id = dd.id_doc_salida
    JOIN bal_balon b ON b.id = dd.id_balon
    LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
    LEFT JOIN com_comprobante_compra c ON c.id = dd.id_comprobante_compra AND c.estado = 1
    CROSS JOIN LATERAL (
        SELECT
            COALESCE(BOOL_OR(tm.nombre = 'ENTRADA_PLANTA_EXTERNA' AND m.id_documento_detalle = dd.id), FALSE) AS planta,
            COALESCE(BOOL_OR(
                tm.nombre = 'ENTRADA_LLENADO' AND td.nombre = 'RECARGA' AND m.id_documento_origen = d.id
            ), FALSE) AS recojo
        FROM inv_movimiento m
        JOIN gen_lista_opciones tm ON tm.id = m.id_tipo_movimiento
        LEFT JOIN gen_lista_opciones td ON td.id = m.id_tipo_documento_origen
        WHERE m.estado = 1
          AND m.naturaleza = 'BALON'
          AND m.id_balon = dd.id_balon
    ) mov
    WHERE dd.id_doc_salida = p_id_doc_salida
      AND dd.estado = 1
    ORDER BY dd.item;
$function$;

-- La cabecera de la guía de recarga apunta a su última compra vigente (la leen Actividades y otras consultas)
DROP FUNCTION IF EXISTS public.bal_refrescar_cabecera_recarga_planta (p_id_doc_salida integer, p_id_usuario_auditoria integer);

CREATE OR REPLACE FUNCTION public.bal_refrescar_cabecera_recarga_planta (
  p_id_doc_salida integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS void LANGUAGE sql AS $function$
    UPDATE doc_salida d
    SET id_comprobante_compra = u.id,
        serie_factura = CASE WHEN u.id IS NOT NULL THEN d.serie_factura END,
        numero_factura = CASE WHEN u.id IS NOT NULL THEN d.numero_factura END,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    FROM (
        SELECT MAX(c.id) AS id
        FROM com_comprobante_compra c
        WHERE c.id_doc_salida = p_id_doc_salida AND c.estado = 1
    ) u
    WHERE d.id = p_id_doc_salida;
$function$;

-- Registra la prueba hidrostática de una recarga en planta en el historial
DROP FUNCTION IF EXISTS public.bal_sync_ph_desde_orden_salida (
  p_id_doc_salida integer,
  p_id_usuario_auditoria integer
);

DROP FUNCTION IF EXISTS public.bal_sync_ph_desde_orden_salida (
  p_id_doc_salida integer,
  p_id_usuario_auditoria integer,
  p_balones integer[],
  p_fecha date
);

CREATE OR REPLACE FUNCTION public.bal_sync_ph_desde_orden_salida (
  p_id_doc_salida integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer,
  p_balones integer[] DEFAULT NULL::integer[],
  p_fecha date DEFAULT NULL::date
) RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    v_doc RECORD;
    v_id_balon INTEGER;
    v_observacion VARCHAR;
BEGIN
    -- p_balones: solo los cilindros de ese ingreso (NULL = todos los de la orden).
    SELECT d.id, d.numero, COALESCE(p_fecha, d.fecha_prueba_hidrostatica) AS fecha_prueba_hidrostatica
    INTO v_doc
    FROM doc_salida d
    WHERE d.id = p_id_doc_salida AND d.estado = 1;

    IF NOT FOUND OR v_doc.fecha_prueba_hidrostatica IS NULL THEN
        RETURN;
    END IF;

    v_observacion := format(
        'Retorno de recarga en planta externa (orden %s)',
        COALESCE(NULLIF(TRIM(v_doc.numero), ''), '#' || p_id_doc_salida)
    );

    FOR v_id_balon IN
        SELECT DISTINCT dd.id_balon
        FROM doc_salida_detalle dd
        WHERE dd.id_doc_salida = p_id_doc_salida
          AND dd.estado = 1
          AND dd.id_balon IS NOT NULL
          AND (p_balones IS NULL OR dd.id_balon = ANY (p_balones))
    LOOP
        CONTINUE WHEN EXISTS (
            SELECT 1
            FROM bal_balon_ph_historial
            WHERE id_doc_salida = p_id_doc_salida
              AND id_balon = v_id_balon
              AND estado = 1
        );

        PERFORM bal_registrar_ph_historial(
            p_id_balon             => v_id_balon,
            p_fecha_prueba         => v_doc.fecha_prueba_hidrostatica,
            p_observacion          => v_observacion,
            p_id_doc_salida        => p_id_doc_salida,
            p_id_usuario_auditoria => p_id_usuario_auditoria
        );
    END LOOP;
END;
$function$;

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

-- Registra el ingreso de los cilindros de una recarga en planta externa: balones, gas y ficha.
-- Se puede repetir hasta que no quede ninguno en planta; p_balones = los que llegaron (NULL = todos
-- los que faltan). p_gas_llegados = [{id_balon, cantidad}]: gas que trajo cada cilindro sin comprobante, en
-- la unidad de su capacidad; entra una sola vez y la compra que lo cubra después no vuelve a moverlo.
DROP FUNCTION IF EXISTS public.bal_finalizar_recarga_planta (
  p_id_recarga_planta integer,
  p_id_comprobante_compra integer,
  p_fecha_llegada_almacen date,
  p_id_almacen integer,
  p_id_proveedor integer,
  p_guardar_balones_almacen boolean,
  p_lote character varying,
  p_fecha_vencimiento_lote date,
  p_fecha_prueba_hidrostatica date,
  p_id_usuario_auditoria integer,
  p_id_lote_protocolo integer
);

DROP FUNCTION IF EXISTS public.bal_finalizar_recarga_planta (
  p_id_recarga_planta integer,
  p_id_comprobante_compra integer,
  p_fecha_llegada_almacen date,
  p_id_almacen integer,
  p_id_proveedor integer,
  p_guardar_balones_almacen boolean,
  p_lote character varying,
  p_fecha_vencimiento_lote date,
  p_fecha_prueba_hidrostatica date,
  p_id_usuario_auditoria integer,
  p_id_lote_protocolo integer,
  p_balones integer[],
  p_serie_guia_ingreso character varying,
  p_numero_guia_ingreso character varying
);

DROP FUNCTION IF EXISTS public.bal_finalizar_recarga_planta (
  p_id_recarga_planta integer,
  p_id_comprobante_compra integer,
  p_fecha_llegada_almacen date,
  p_id_almacen integer,
  p_id_proveedor integer,
  p_guardar_balones_almacen boolean,
  p_lote character varying,
  p_fecha_vencimiento_lote date,
  p_fecha_prueba_hidrostatica date,
  p_id_usuario_auditoria integer,
  p_id_lote_protocolo integer,
  p_balones integer[],
  p_serie_guia_ingreso character varying,
  p_numero_guia_ingreso character varying,
  p_gas_llegados jsonb
);

CREATE OR REPLACE FUNCTION public.bal_finalizar_recarga_planta (
  p_id_recarga_planta integer,
  p_id_comprobante_compra integer,
  p_fecha_llegada_almacen date,
  p_id_almacen integer,
  p_id_proveedor integer DEFAULT NULL::integer,
  p_guardar_balones_almacen boolean DEFAULT FALSE,
  p_lote character varying DEFAULT NULL::character varying,
  p_fecha_vencimiento_lote date DEFAULT NULL::date,
  p_fecha_prueba_hidrostatica date DEFAULT NULL::date,
  p_id_usuario_auditoria integer DEFAULT NULL::integer,
  p_id_lote_protocolo integer DEFAULT NULL::integer,
  p_balones integer[] DEFAULT NULL::integer[],
  p_serie_guia_ingreso character varying DEFAULT NULL::character varying,
  p_numero_guia_ingreso character varying DEFAULT NULL::character varying,
  p_gas_llegados jsonb DEFAULT NULL::jsonb
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_orden RECORD;
    v_id_estado_en_almacen INTEGER;
    v_retorno_fisico BOOLEAN;
    v_ingresan INTEGER[];
    v_rechazo TEXT;
    v_ingreso_previo BOOLEAN;
    v_det RECORD;
    v_mov JSON;
    v_gas JSON;
    v_id_balones INTEGER[];
    v_id_lote_aplicar INTEGER;
    v_aplic JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT d.id, d.id_comprobante_compra, ec.nombre AS estado_ciclo, tor.nombre AS tipo_orden
    INTO v_orden
    FROM doc_salida d
    JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
    JOIN gen_lista_opciones tor ON tor.id = d.id_tipo_orden
    WHERE d.id = p_id_recarga_planta AND d.estado = 1
    FOR UPDATE OF d;

    IF NOT FOUND THEN
        RETURN json_build_object(
            'error', 'La orden de recarga en planta externa no existe o está anulada',
            'registro', NULL
        );
    END IF;

    IF v_orden.tipo_orden <> 'RECARGA_PLANTA_EXTERNA' THEN
        RETURN json_build_object(
            'error', 'El documento no es una orden de recarga en planta externa',
            'registro', NULL
        );
    END IF;

    IF v_orden.estado_ciclo NOT IN ('GENERADA', 'EMITIDA_SUNAT') THEN
        RETURN json_build_object(
            'error', CASE
                WHEN v_orden.estado_ciclo = 'ANULADA' THEN 'La orden está anulada'
                ELSE 'La orden aún está en borrador: genérala antes de registrar el retorno'
            END,
            'registro', NULL
        );
    END IF;

    -- No se recibe en almacén lo que sigue en un reparto sin terminar.
    IF p_guardar_balones_almacen THEN
        SELECT r.aviso || ' para poder registrar el ingreso' INTO v_rechazo
        FROM age_reparto_activo_orden(p_id_recarga_planta) r;
        IF v_rechazo IS NOT NULL THEN
            RETURN json_build_object('error', v_rechazo, 'registro', NULL);
        END IF;
    END IF;

    SELECT COALESCE(BOOL_OR(c.llego AND NOT c.por_recojo), FALSE)
    INTO v_retorno_fisico
    FROM bal_cilindros_recarga_planta(p_id_recarga_planta) c;
    v_ingreso_previo := v_retorno_fisico;

    IF p_guardar_balones_almacen THEN
        IF p_balones IS NULL THEN
            SELECT array_agg(c.id_balon ORDER BY c.item) INTO v_ingresan
            FROM bal_cilindros_recarga_planta(p_id_recarga_planta) c
            WHERE NOT c.llego;

            IF v_ingresan IS NULL THEN
                RETURN json_build_object(
                    'error', 'El ingreso de todos los cilindros de esta orden ya fue registrado; no se vuelve a mover inventario',
                    'registro', NULL
                );
            END IF;
        ELSE
            SELECT array_agg(DISTINCT x) INTO v_ingresan FROM unnest(p_balones) x WHERE x IS NOT NULL;

            IF v_ingresan IS NULL THEN
                RETURN json_build_object('error', 'Marca al menos un cilindro que haya llegado', 'registro', NULL);
            END IF;

            SELECT string_agg(COALESCE(b.codigo_balon, '#' || x), ', ') INTO v_rechazo
            FROM unnest(v_ingresan) x
            LEFT JOIN bal_balon b ON b.id = x
            WHERE NOT EXISTS (
                SELECT 1 FROM bal_cilindros_recarga_planta(p_id_recarga_planta) c WHERE c.id_balon = x
            );

            IF v_rechazo IS NOT NULL THEN
                RETURN json_build_object(
                    'error', format('El cilindro %s no pertenece a esta orden de recarga', v_rechazo),
                    'registro', NULL
                );
            END IF;

            SELECT string_agg(b.codigo_balon, ', ' ORDER BY c.item) INTO v_rechazo
            FROM bal_cilindros_recarga_planta(p_id_recarga_planta) c
            JOIN bal_balon b ON b.id = c.id_balon
            WHERE c.id_balon = ANY (v_ingresan) AND c.llego;

            IF v_rechazo IS NOT NULL THEN
                RETURN json_build_object(
                    'error', format('El cilindro %s ya ingresó al almacén con esta orden', v_rechazo),
                    'registro', NULL
                );
            END IF;
        END IF;

        -- Un cilindro que figura en otro lado (con un cliente, de baja…) no se pisa.
        SELECT string_agg(
                   format('%s (%s)', b.codigo_balon, COALESCE(NULLIF(TRIM(eb.descripcion), ''), eb.nombre, 'sin estado')),
                   ', ' ORDER BY b.codigo_balon
               )
        INTO v_rechazo
        FROM bal_balon b
        LEFT JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
        WHERE b.id = ANY (v_ingresan)
          AND (b.estado <> 1 OR COALESCE(eb.nombre, '') NOT IN ('EN_RECARGA_EXTERNA', 'DISPONIBLE'));

        IF v_rechazo IS NOT NULL THEN
            RETURN json_build_object(
                'error', format('No se puede registrar el ingreso: ya no figura en recarga externa el cilindro %s', v_rechazo),
                'registro', NULL
            );
        END IF;

        -- Gas anotado: solo de cilindros que ingresan ahora, mayor a cero y sin pasar su capacidad.
        SELECT string_agg(
                   CASE
                       WHEN b.id IS NULL OR NOT (b.id = ANY (v_ingresan))
                           THEN format('el cilindro %s no está entre los que llegaron', COALESCE(b.codigo_balon, '#' || g.id_balon))
                       WHEN bal_peso_recarga_balon(b.id) IS NULL OR COALESCE(b.id_producto_gas, tb.id_gas) IS NULL
                           THEN format('el cilindro %s no tiene gas o capacidad en su ficha', b.codigo_balon)
                       WHEN COALESCE(g.cantidad, 0) <= 0
                           THEN format('indica cuánto gas trae el cilindro %s', b.codigo_balon)
                       ELSE format('el cilindro %s admite como máximo %s', b.codigo_balon, TRIM_SCALE(tb.capacidad))
                   END,
                   '; ' ORDER BY b.codigo_balon
               )
        INTO v_rechazo
        FROM jsonb_to_recordset(COALESCE(p_gas_llegados, '[]'::JSONB)) AS g(id_balon integer, cantidad numeric)
        LEFT JOIN bal_balon b ON b.id = g.id_balon
        LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
        WHERE b.id IS NULL
           OR NOT (b.id = ANY (v_ingresan))
           OR bal_peso_recarga_balon(b.id) IS NULL
           OR COALESCE(b.id_producto_gas, tb.id_gas) IS NULL
           OR COALESCE(g.cantidad, 0) <= 0
           OR g.cantidad > tb.capacidad;

        IF v_rechazo IS NOT NULL THEN
            RETURN json_build_object('error', format('Gas de los cilindros: %s', v_rechazo), 'registro', NULL);
        END IF;

        IF p_id_almacen IS NULL OR NOT EXISTS (
            SELECT 1 FROM gen_almacen WHERE id = p_id_almacen AND estado = 1
        ) THEN
            RETURN json_build_object(
                'error', 'Indica el almacén al que llegan los cilindros',
                'registro', NULL
            );
        END IF;
    END IF;

    UPDATE doc_salida
    SET id_comprobante_compra = COALESCE(p_id_comprobante_compra, id_comprobante_compra),
        fecha_llegada_almacen = CASE
            WHEN p_guardar_balones_almacen OR v_retorno_fisico
                THEN COALESCE(p_fecha_llegada_almacen, fecha_llegada_almacen)
            ELSE fecha_llegada_almacen
        END,
        fecha_retorno = CASE
            WHEN p_guardar_balones_almacen OR v_retorno_fisico
                THEN COALESCE(p_fecha_llegada_almacen, fecha_retorno)
            ELSE fecha_retorno
        END,
        id_almacen_retorno = CASE
            WHEN p_guardar_balones_almacen THEN COALESCE(p_id_almacen, id_almacen_retorno)
            ELSE id_almacen_retorno
        END,
        serie_guia_ingreso = COALESCE(NULLIF(TRIM(p_serie_guia_ingreso), ''), serie_guia_ingreso),
        numero_guia_ingreso = COALESCE(NULLIF(TRIM(p_numero_guia_ingreso), ''), numero_guia_ingreso),
        id_proveedor = COALESCE(p_id_proveedor, id_proveedor),
        lote = COALESCE(p_lote, lote),
        fecha_vencimiento_lote = COALESCE(p_fecha_vencimiento_lote, fecha_vencimiento_lote),
        fecha_prueba_hidrostatica = COALESCE(p_fecha_prueba_hidrostatica, fecha_prueba_hidrostatica),
        id_lote_protocolo = COALESCE(p_id_lote_protocolo, id_lote_protocolo),
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id_recarga_planta;

    IF p_id_comprobante_compra IS NOT NULL THEN
        UPDATE com_comprobante_compra
        SET id_doc_salida = p_id_recarga_planta
        WHERE id = p_id_comprobante_compra AND id_doc_salida IS NULL;

        -- Vínculo sin detalle de cilindros: la compra cubre los que aún no tienen comprobante.
        IF NOT EXISTS (
            SELECT 1 FROM doc_salida_detalle
            WHERE id_doc_salida = p_id_recarga_planta AND estado = 1 AND id_comprobante_compra = p_id_comprobante_compra
        ) THEN
            UPDATE doc_salida_detalle dd
            SET id_comprobante_compra = p_id_comprobante_compra
            FROM bal_cilindros_recarga_planta(p_id_recarga_planta) c
            WHERE dd.id = c.id_detalle AND c.id_comprobante_compra IS NULL;
        END IF;
    END IF;

    IF p_guardar_balones_almacen THEN
        UPDATE doc_salida_detalle
        SET fecha_llegada = COALESCE(p_fecha_llegada_almacen, CURRENT_DATE),
            id_almacen_llegada = p_id_almacen,
            -- Con comprobante manda lo facturado.
            cantidad_gas_llegada = CASE WHEN id_comprobante_compra IS NULL THEN (
                SELECT MAX(g.cantidad)
                FROM jsonb_to_recordset(COALESCE(p_gas_llegados, '[]'::JSONB)) AS g(id_balon integer, cantidad numeric)
                WHERE g.id_balon = doc_salida_detalle.id_balon
            ) END,
            serie_guia_ingreso = NULLIF(TRIM(p_serie_guia_ingreso), ''),
            numero_guia_ingreso = NULLIF(TRIM(p_numero_guia_ingreso), ''),
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_doc_salida = p_id_recarga_planta
          AND estado = 1
          AND id_balon = ANY (v_ingresan);

        SELECT lo.id INTO v_id_estado_en_almacen
        FROM gen_lista_opciones lo
        JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'EstadoBalon' AND lo.nombre = 'DISPONIBLE' AND lo.estado = 1
        LIMIT 1;

        FOR v_det IN
            SELECT
                d.id AS id_detalle,
                d.id_balon
            FROM doc_salida_detalle d
            WHERE d.id_doc_salida = p_id_recarga_planta
              AND d.estado = 1
              AND d.id_balon = ANY (v_ingresan)
            ORDER BY d.item
        LOOP
            PERFORM bal_actualizar_balon(
                p_id                   => v_det.id_balon,
                p_id_almacen           => p_id_almacen,
                p_id_estado_balon      => v_id_estado_en_almacen,
                p_id_usuario_auditoria => p_id_usuario_auditoria
            );

            v_mov := inv_registrar_movimiento(
                p_naturaleza                   => 'BALON',
                p_codigo_tipo_movimiento       => 'ENTRADA_PLANTA_EXTERNA',
                p_fecha                        => LOCALTIMESTAMP,
                p_id_producto                  => NULL,
                p_id_balon                     => v_det.id_balon,
                p_cantidad                     => 1,
                p_id_almacen_destino           => p_id_almacen,
                p_id_cliente                   => p_id_proveedor,
                p_codigo_tipo_documento_origen => 'ORDEN_SALIDA',
                p_id_documento_origen          => p_id_recarga_planta,
                p_glosa                        => format(
                    'Entrada por recarga en planta externa (orden #%s)', p_id_recarga_planta
                ),
                p_id_usuario_auditoria         => p_id_usuario_auditoria,
                p_id_documento_detalle         => v_det.id_detalle
            );

            IF v_mov->>'error' IS NOT NULL THEN
                RAISE EXCEPTION 'No se pudo registrar la entrada del balón %: %',
                    v_det.id_balon, v_mov->>'error';
            END IF;
        END LOOP;

        v_retorno_fisico := TRUE;

        v_gas := bal_sincronizar_gas_retorno_planta(p_id_recarga_planta, p_id_usuario_auditoria);
    END IF;

    -- El lote y la P.H. de la cabecera son del primer ingreso: los siguientes solo usan los que se indiquen.
    v_id_lote_aplicar := p_id_lote_protocolo;
    IF v_id_lote_aplicar IS NULL AND NOT (p_guardar_balones_almacen AND v_ingreso_previo) THEN
        SELECT d.id_lote_protocolo INTO v_id_lote_aplicar FROM doc_salida d WHERE d.id = p_id_recarga_planta;
    END IF;

    IF v_id_lote_aplicar IS NOT NULL THEN
        SELECT array_agg(d.id_balon ORDER BY d.item)
        INTO v_id_balones
        FROM doc_salida_detalle d
        WHERE d.id_doc_salida = p_id_recarga_planta
          AND d.estado = 1
          AND d.id_balon IS NOT NULL
          AND (v_ingresan IS NULL OR d.id_balon = ANY (v_ingresan));

        IF array_length(v_id_balones, 1) IS NOT NULL THEN
            v_aplic := bal_aplicar_lote_protocolo_balones(
                v_id_lote_aplicar,
                array_to_json(v_id_balones),
                p_id_usuario_auditoria,
                p_id_recarga_planta
            );
            IF v_aplic->>'error' IS NOT NULL THEN
                RAISE EXCEPTION '%', v_aplic->>'error';
            END IF;
        ELSIF p_id_lote_protocolo IS NOT NULL THEN
            UPDATE doc_salida
            SET id_lote_protocolo = p_id_lote_protocolo
            WHERE id = p_id_recarga_planta AND estado = 1
              AND id_lote_protocolo IS DISTINCT FROM p_id_lote_protocolo;
        END IF;
    END IF;

    IF v_retorno_fisico
       AND (p_fecha_prueba_hidrostatica IS NOT NULL OR NOT (p_guardar_balones_almacen AND v_ingreso_previo))
    THEN
        PERFORM bal_sync_ph_desde_orden_salida(
            p_id_recarga_planta, p_id_usuario_auditoria, v_ingresan, p_fecha_prueba_hidrostatica
        );
    END IF;

    RETURN json_build_object('error', NULL, 'registro', json_build_object(
        'id_recarga_planta', p_id_recarga_planta,
        'retorno_fisico', v_retorno_fisico,
        'gas', v_gas->'registro'
    ));
END;
$function$;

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

-- Ajusta el gas ingresado por la guía de recarga vinculada a la compra (no hace nada si no tiene guía)
DROP FUNCTION IF EXISTS public.com_sincronizar_gas_recarga_compra (p_id_comprobante integer, p_id_usuario_auditoria integer);

CREATE OR REPLACE FUNCTION public.com_sincronizar_gas_recarga_compra (
  p_id_comprobante integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    v_id_doc_salida INTEGER;
BEGIN
    SELECT d.id INTO v_id_doc_salida
    FROM com_comprobante_compra c
    JOIN doc_salida d ON d.id = c.id_doc_salida AND d.estado = 1
    WHERE c.id = p_id_comprobante AND c.estado = 1;

    IF FOUND THEN
        PERFORM bal_sincronizar_gas_retorno_planta(v_id_doc_salida, p_id_usuario_auditoria);
    END IF;
END;
$function$;

-- Gas que ya ingresó al stock al llegar, sin comprobante, los cilindros que cubre una compra de recarga
-- (cantidad_gas_llegada), frente a lo que la compra factura. En la unidad del producto.
--   · completo: todos sus cilindros de ese gas ya ingresaron, así que la compra debe llevar esa cantidad;
--   · maximo: lo ingresado más la capacidad de los demás (NULL si alguno no tiene capacidad).
-- p_id_detalle y p_cantidad evalúan una línea con otra cantidad antes de guardarla.
DROP FUNCTION IF EXISTS public.com_gas_ingresado_compra (
  p_id_comprobante integer,
  p_id_detalle integer,
  p_cantidad numeric
);

CREATE OR REPLACE FUNCTION public.com_gas_ingresado_compra (
  p_id_comprobante integer,
  p_id_detalle integer DEFAULT NULL::integer,
  p_cantidad numeric DEFAULT NULL::numeric
) RETURNS TABLE (
  id_producto integer,
  ingresado numeric,
  facturado numeric,
  maximo numeric,
  completo boolean
) LANGUAGE sql STABLE AS $function$
    SELECT g.id_producto_gas,
           g.ingresado,
           COALESCE((
               SELECT SUM(inv_convertir_a_unidad_producto(
                   cd.id_producto,
                   CASE WHEN cd.id = p_id_detalle THEN p_cantidad ELSE cd.cantidad END,
                   cd.id_unidad_medida
               ))
               FROM com_comprobante_compra_detalle cd
               WHERE cd.id_comprobante = p_id_comprobante AND cd.estado = 1 AND cd.id_producto = g.id_producto_gas
           ), 0),
           g.maximo,
           g.completo
    FROM (
        SELECT x.id_producto_gas,
               SUM(x.anotado) AS ingresado,
               CASE WHEN BOOL_AND(COALESCE(x.anotado, x.capacidad) IS NOT NULL)
                    THEN SUM(COALESCE(x.anotado, x.capacidad)) END AS maximo,
               BOOL_AND(x.anotado IS NOT NULL) AS completo
        FROM (
            SELECT cr.id_producto_gas,
                   bal_peso_recarga_balon(cr.id_balon) AS capacidad,
                   inv_convertir_a_unidad_producto(cr.id_producto_gas, dd.cantidad_gas_llegada, tb.id_unidad_medida) AS anotado
            FROM com_comprobante_compra c
            CROSS JOIN LATERAL bal_cilindros_recarga_planta(c.id_doc_salida) cr
            JOIN doc_salida_detalle dd ON dd.id = cr.id_detalle
            JOIN bal_balon b ON b.id = cr.id_balon
            LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
            WHERE c.id = p_id_comprobante
              AND cr.id_comprobante_compra = c.id
              AND cr.id_producto_gas IS NOT NULL
        ) x
        GROUP BY x.id_producto_gas
        HAVING COUNT(x.anotado) > 0
    ) g;
$function$;

-- El gas que ya ingresó al llegar sus cilindros no se cambia desde la compra: solo se le asocia el
-- comprobante. Devuelve el motivo del rechazo; NULL = correcto.
DROP FUNCTION IF EXISTS public.com_validar_gas_ingresado_compra (
  p_id_comprobante integer,
  p_id_producto integer,
  p_id_detalle integer,
  p_cantidad numeric
);

CREATE OR REPLACE FUNCTION public.com_validar_gas_ingresado_compra (
  p_id_comprobante integer,
  p_id_producto integer DEFAULT NULL::integer,
  p_id_detalle integer DEFAULT NULL::integer,
  p_cantidad numeric DEFAULT NULL::numeric
) RETURNS text LANGUAGE plpgsql STABLE AS $function$
DECLARE
    -- Diferencia que puede dejar la conversión de unidades
    c_tolerancia CONSTANT NUMERIC := 0.005;
    v_gas RECORD;
BEGIN
    FOR v_gas IN
        SELECT g.*, p.nombre, COALESCE(' ' || um.nombre, '') AS unidad
        FROM com_gas_ingresado_compra(p_id_comprobante, p_id_detalle, p_cantidad) g
        JOIN pro_producto p ON p.id = g.id_producto
        LEFT JOIN gen_lista_opciones um ON um.id = p.id_unidad_medida
        WHERE p_id_producto IS NULL OR g.id_producto = p_id_producto
        ORDER BY p.nombre
    LOOP
        IF v_gas.completo AND ABS(v_gas.facturado - v_gas.ingresado) > c_tolerancia THEN
            RETURN format(
                '%s: ya ingresaron %s%s al llegar los cilindros y esa cantidad no se puede cambiar en la compra',
                v_gas.nombre, TRIM_SCALE(v_gas.ingresado), v_gas.unidad
            );
        ELSIF NOT v_gas.completo AND v_gas.facturado <= v_gas.ingresado + c_tolerancia THEN
            RETURN format(
                '%s: la cantidad debe superar %s%s, que ya ingresaron al llegar parte de los cilindros',
                v_gas.nombre, TRIM_SCALE(v_gas.ingresado), v_gas.unidad
            );
        ELSIF NOT v_gas.completo AND v_gas.facturado > v_gas.maximo + c_tolerancia THEN
            RETURN format(
                '%s: la cantidad no puede pasar de %s%s (lo que ya ingresó más la capacidad de los demás cilindros)',
                v_gas.nombre, TRIM_SCALE(v_gas.maximo), v_gas.unidad
            );
        END IF;
    END LOOP;

    RETURN NULL;
END;
$function$;

-- Obtiene compra por id
DROP FUNCTION IF EXISTS public.com_obtener_compra (p_id integer);

CREATE OR REPLACE FUNCTION public.com_obtener_compra (p_id integer) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_cabecera JSON;
    v_detalle  JSON;
    v_cuenta   JSON;
BEGIN
    SELECT json_build_object(
        'id',                        c.id,
        'id_tipo_comprobante',       c.id_tipo_comprobante,
        'tipo_comprobante',          tc.nombre,
        'serie',                     c.serie,
        'numero',                    c.numero,
        'fecha',                     c.fecha,
        'fecha_emision',             c.fecha_emision,
        'id_proveedor',              c.id_proveedor,
        'proveedor',                 COALESCE(
                                          NULLIF(TRIM(pr.razon_social), ''),
                                          NULLIF(TRIM(CONCAT_WS(' ', pr.nombres, pr.apellido_paterno, pr.apellido_materno)), ''),
                                          pr.numero_documento
                                      ),
        'proveedor_documento',       pr.numero_documento,
        'id_tipo_registro',          c.id_tipo_registro,
        'tipo_registro',             tr.nombre,
        'id_categoria_gasto',        c.id_categoria_gasto,
        'categoria_gasto',           cat.nombre,
        'id_sucursal',               c.id_sucursal,
        'sucursal',                  suc.nombre,
        'id_almacen',                c.id_almacen,
        'almacen',                   alm.nombre,
        'id_moneda',                 c.id_moneda,
        'moneda',                    mon.nombre,
        'id_condicion_pago',         c.id_condicion_pago,
        'condicion_pago',            cp.nombre,
        'id_medio_pago',             c.id_medio_pago,
        'medio_pago',                mp.nombre,
        'id_cuenta_bancaria',        c.id_cuenta_bancaria,
        'cuenta_bancaria',           COALESCE(cb.alias, cb.titular, cb.numero_cuenta),
        'numero_operacion',          c.numero_operacion,
        'sub_total',                 c.sub_total,
        'igv',                       c.igv,
        'porcentaje_igv',            c.porcentaje_igv,
        'total_importe',             c.total_importe,
        'afecta_inventario',         c.afecta_inventario,
        'declarar_sunat',            c.declarar_sunat,
        'glosa',                     c.glosa,
        'id_estado',                 c.id_estado,
        'estado_pago',               est.nombre,
        'estado',                    c.estado,
        'id_comprobante_referencia', c.id_comprobante_referencia,
        'id_recarga_planta',         c.id_doc_salida,
        'numero_recarga_planta',     rp.numero,
        'tiene_movimientos_inventario', com_tiene_movimientos_inventario(c.id),
        -- Compra de recarga en planta: el gas no ingresa por la compra sino con el
        -- retorno de los balones que cubre (ENTRADA_PLANTA_EXTERNA). NULL si no aplica.
        'gas_retorno_planta',        CASE
                                          WHEN c.id_doc_salida IS NULL OR NOT EXISTS (
                                              SELECT 1
                                              FROM com_comprobante_compra_detalle gd
                                              JOIN pro_producto gp ON gp.id = gd.id_producto
                                              WHERE gd.id_comprobante = c.id
                                                AND gd.estado = 1
                                                AND COALESCE(gp.es_gas, FALSE)
                                          ) THEN NULL
                                          ELSE (
                                              SELECT CASE
                                                  WHEN COUNT(*) FILTER (WHERE cr.llego AND NOT cr.por_recojo) = 0 THEN 'PENDIENTE'
                                                  WHEN BOOL_AND(cr.llego AND NOT cr.por_recojo) THEN 'INGRESADO'
                                                  ELSE 'PARCIAL'
                                              END
                                              FROM bal_cilindros_recarga_planta(c.id_doc_salida) cr
                                              WHERE cr.id_comprobante_compra = c.id
                                          )
                                      END,
        'puede_modificarse_parcial', (c.estado = 1),
        'fecha_creacion',            c.fecha_creacion,
        'fecha_modificacion',        c.fecha_modificacion
    )
    INTO v_cabecera
    FROM com_comprobante_compra c
    LEFT JOIN cli_clientes pr             ON pr.id = c.id_proveedor
    LEFT JOIN gen_lista_opciones tc       ON tc.id = c.id_tipo_comprobante
    LEFT JOIN gen_lista_opciones tr       ON tr.id = c.id_tipo_registro
    LEFT JOIN gen_lista_opciones cat      ON cat.id = c.id_categoria_gasto
    LEFT JOIN gen_sucursal suc            ON suc.id = c.id_sucursal
    LEFT JOIN gen_almacen alm             ON alm.id = c.id_almacen
    LEFT JOIN gen_lista_opciones mon      ON mon.id = c.id_moneda
    LEFT JOIN gen_condicion_pago cp       ON cp.id = c.id_condicion_pago
    LEFT JOIN gen_lista_opciones mp       ON mp.id = c.id_medio_pago
    LEFT JOIN gen_cuenta_bancaria cb      ON cb.id = c.id_cuenta_bancaria
    LEFT JOIN gen_lista_opciones est      ON est.id = c.id_estado
    LEFT JOIN doc_salida rp               ON rp.id = c.id_doc_salida
    WHERE c.id = p_id;

    IF v_cabecera IS NULL THEN
        RETURN json_build_object('error', 'La compra no existe', 'registro', NULL);
    END IF;

    SELECT COALESCE(json_agg(d ORDER BY (d->>'item')::INTEGER), '[]'::json)
    INTO v_detalle
    FROM (
        SELECT json_build_object(
            'id',                     cd.id,
            'item',                   cd.item,
            'id_producto',            cd.id_producto,
            'codigo_producto',        p.codigo,
            'nombre_producto',        p.nombre,
            'descripcion',            cd.descripcion,
            'id_unidad_medida',       cd.id_unidad_medida,
            'unidad_medida',          um.nombre,
            'id_almacen',             cd.id_almacen,
            'almacen',                alm2.nombre,
            'cantidad',               cd.cantidad,
            'precio_unitario',        cd.precio_unitario,
            'importe',                cd.importe,
            'afecta_stock',           cd.afecta_stock,
            'es_gas',                 COALESCE(p.es_gas, FALSE),
            -- Recarga en planta: gas que ya ingresó al llegar los cilindros sin comprobante. Bloqueada =
            -- es toda la cantidad, así que la compra no la puede cambiar.
            'gas_ya_ingresado',       gi.ingresado,
            'cantidad_bloqueada',     COALESCE(gi.completo AND ABS(gi.facturado - gi.ingresado) <= 0.005, FALSE),
            'id_clasificacion_gasto', cd.id_clasificacion_gasto,
            'clasificacion_gasto',    CASE WHEN cg.id IS NOT NULL
                                          THEN cg.grupo || ' > ' || cg.subgrupo || ' > ' || cg.sub_subgrupo
                                          ELSE NULL END,
            'id_estado_pago',         cd.id_estado_pago,
            'fecha_pago',             cd.fecha_pago,
            'estado',                 cd.estado
        ) AS d
        FROM com_comprobante_compra_detalle cd
        JOIN pro_producto p                        ON p.id = cd.id_producto
        LEFT JOIN gen_lista_opciones um             ON um.id = cd.id_unidad_medida
        LEFT JOIN gen_almacen alm2                  ON alm2.id = cd.id_almacen
        LEFT JOIN gen_clasificacion_gasto cg        ON cg.id = cd.id_clasificacion_gasto
        LEFT JOIN com_gas_ingresado_compra(p_id) gi ON gi.id_producto = cd.id_producto
        WHERE cd.id_comprobante = p_id
          AND cd.estado = 1
    ) sub;

    SELECT json_build_object(
        'id', fc.id,
        'descripcion', fc.descripcion,
        'numero_cuotas_total', fc.numero_cuotas_total,
        'monto_pendiente', fc.monto_pendiente,
        'monto_abonado', COALESCE(fc.monto_abonado, 0),
        'saldo', COALESCE(fc.monto_saldo, fc.monto_pendiente - COALESCE(fc.monto_abonado, 0)),
        'fecha_vencimiento', fc.fecha_vencimiento,
        'cuotas', (
            SELECT COALESCE(json_agg(
                json_build_object(
                    'id', h.id,
                    'numero_cuota', h.numero_cuota,
                    'fecha_vencimiento', h.fecha_vencimiento,
                    'monto_pendiente', h.monto_pendiente,
                    'monto_abonado', COALESCE(h.monto_abonado, 0),
                    'saldo', COALESCE(h.monto_saldo, h.monto_pendiente - COALESCE(h.monto_abonado, 0))
                ) ORDER BY h.numero_cuota
            ), '[]'::json)
            FROM fin_cuenta h
            WHERE h.id_cuenta_padre = fc.id AND h.estado = 1
        )
    )
    INTO v_cuenta
    FROM fin_cuenta fc
    WHERE fc.id_comprobante_compra = p_id
      AND fc.estado = 1
      AND fc.id_cuenta_padre IS NULL
    ORDER BY fc.id
    LIMIT 1;

    RETURN json_build_object(
        'error', NULL,
        'registro', json_build_object(
            'cabecera', v_cabecera,
            'detalle', v_detalle,
            -- Recarga en planta externa: cilindros de la guía que cubre esta compra.
            'cilindros', (
                SELECT COALESCE(json_agg(json_build_object(
                    'id_balon', cr.id_balon,
                    'codigo_balon', b.codigo_balon,
                    'numero_serie', b.numero_serie,
                    'nombre_tipo_balon', tb.nombre,
                    'nombre_gas', pg.nombre,
                    'llego', cr.llego,
                    'fecha_llegada', cr.fecha_llegada
                ) ORDER BY cr.item), '[]'::json)
                FROM com_comprobante_compra c
                CROSS JOIN LATERAL bal_cilindros_recarga_planta(c.id_doc_salida) cr
                JOIN bal_balon b ON b.id = cr.id_balon
                LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
                LEFT JOIN pro_producto pg ON pg.id = cr.id_producto_gas
                WHERE c.id = p_id AND cr.id_comprobante_compra = c.id
            ),
            'cuenta_por_pagar', v_cuenta
        )
    );
END;
$function$;

-- Corrige qué cilindros de la guía de recarga cubre una compra ya registrada
DROP FUNCTION IF EXISTS public.com_asignar_cilindros_compra (
  p_id_comprobante integer,
  p_balones integer[],
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.com_asignar_cilindros_compra (
  p_id_comprobante integer,
  p_balones integer[],
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_doc_salida INTEGER;
    v_balones INTEGER[];
    v_error TEXT;
    v_linea RECORD;
    v_result JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT id_doc_salida INTO v_id_doc_salida
    FROM com_comprobante_compra
    WHERE id = p_id_comprobante AND estado = 1
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN json_build_object('error', 'La compra no existe o está anulada', 'registro', NULL);
    END IF;

    PERFORM 1 FROM doc_salida WHERE id = v_id_doc_salida AND estado = 1 FOR UPDATE;
    IF NOT FOUND THEN
        RETURN json_build_object('error', 'La compra no está vinculada a una orden de recarga', 'registro', NULL);
    END IF;

    SELECT array_agg(DISTINCT x) INTO v_balones FROM unnest(p_balones) x WHERE x IS NOT NULL;
    v_error := com_validar_cilindros_compra(v_id_doc_salida, v_balones, p_id_comprobante);
    IF v_error IS NOT NULL THEN
        RETURN json_build_object('error', v_error, 'registro', NULL);
    END IF;

    UPDATE doc_salida_detalle
    SET id_comprobante_compra = CASE WHEN id_balon = ANY (v_balones) THEN p_id_comprobante END,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_doc_salida = v_id_doc_salida
      AND estado = 1
      AND id_balon IS NOT NULL
      AND (id_comprobante_compra = p_id_comprobante) IS DISTINCT FROM (id_balon = ANY (v_balones))
      AND (id_comprobante_compra = p_id_comprobante OR id_balon = ANY (v_balones));

    -- Si todos los cilindros de un gas ya habían ingresado, la compra lleva esa cantidad. Con varias
    -- líneas del mismo gas no se sabe cuál corregir: se ajustan a mano.
    FOR v_linea IN
        SELECT MIN(cd.id) AS id, COUNT(cd.id) AS lineas, g.id_producto,
               ROUND(MIN(cd.cantidad) * g.ingresado / NULLIF(g.facturado, 0), 4) AS cantidad
        FROM com_gas_ingresado_compra(p_id_comprobante) g
        LEFT JOIN com_comprobante_compra_detalle cd
          ON cd.id_comprobante = p_id_comprobante AND cd.estado = 1 AND cd.id_producto = g.id_producto
        WHERE g.completo
        GROUP BY g.id_producto, g.ingresado, g.facturado
    LOOP
        IF v_linea.lineas = 0 THEN
            RAISE EXCEPTION '%. Agrega primero la línea de ese gas',
                com_validar_gas_ingresado_compra(p_id_comprobante, v_linea.id_producto);
        ELSIF v_linea.lineas = 1 THEN
            v_result := com_actualizar_compra_detalle(v_linea.id, v_linea.cantidad, NULL, p_id_usuario_auditoria);
            IF v_result->>'error' IS NOT NULL THEN
                RAISE EXCEPTION '%', v_result->>'error';
            END IF;
        END IF;
    END LOOP;

    PERFORM bal_sincronizar_gas_retorno_planta(v_id_doc_salida, p_id_usuario_auditoria);

    RETURN com_obtener_compra(p_id_comprobante);
END;
$function$;

-- Crea compra
DROP FUNCTION IF EXISTS public.com_crear_compra (
  p_id_tipo_comprobante integer,
  p_serie character varying,
  p_numero character varying,
  p_fecha date,
  p_id_proveedor integer,
  p_id_almacen integer,
  p_detalles jsonb,
  p_id_comprobante_referencia integer,
  p_id_doc_salida integer,
  p_id_tipo_registro integer,
  p_id_categoria_gasto integer,
  p_id_sucursal integer,
  p_id_moneda integer,
  p_id_condicion_pago integer,
  p_declarar_sunat boolean,
  p_glosa character varying,
  p_id_usuario_auditoria integer,
  p_registrar_retorno_balones boolean,
  p_fecha_llegada_almacen date,
  p_lote character varying,
  p_fecha_vencimiento_lote date,
  p_fecha_prueba_hidrostatica date,
  p_serie_guia_ingreso character varying,
  p_numero_guia_ingreso character varying,
  p_fecha_vencimiento_cxp date,
  p_cuotas_cxp jsonb,
  p_id_medio_pago integer,
  p_id_cuenta_bancaria integer,
  p_numero_operacion character varying
);

DROP FUNCTION IF EXISTS public.com_crear_compra (
  p_id_tipo_comprobante integer,
  p_serie character varying,
  p_numero character varying,
  p_fecha date,
  p_id_proveedor integer,
  p_id_almacen integer,
  p_detalles jsonb,
  p_id_comprobante_referencia integer,
  p_id_doc_salida integer,
  p_id_tipo_registro integer,
  p_id_categoria_gasto integer,
  p_id_sucursal integer,
  p_id_moneda integer,
  p_id_condicion_pago integer,
  p_declarar_sunat boolean,
  p_glosa character varying,
  p_id_usuario_auditoria integer,
  p_registrar_retorno_balones boolean,
  p_fecha_llegada_almacen date,
  p_lote character varying,
  p_fecha_vencimiento_lote date,
  p_fecha_prueba_hidrostatica date,
  p_serie_guia_ingreso character varying,
  p_numero_guia_ingreso character varying,
  p_fecha_vencimiento_cxp date,
  p_cuotas_cxp jsonb,
  p_id_medio_pago integer,
  p_id_cuenta_bancaria integer,
  p_numero_operacion character varying,
  p_porcentaje_igv numeric
);

DROP FUNCTION IF EXISTS public.com_crear_compra (
  p_id_tipo_comprobante integer,
  p_serie character varying,
  p_numero character varying,
  p_fecha date,
  p_id_proveedor integer,
  p_id_almacen integer,
  p_detalles jsonb,
  p_id_comprobante_referencia integer,
  p_id_doc_salida integer,
  p_id_tipo_registro integer,
  p_id_categoria_gasto integer,
  p_id_sucursal integer,
  p_id_moneda integer,
  p_id_condicion_pago integer,
  p_declarar_sunat boolean,
  p_glosa character varying,
  p_id_usuario_auditoria integer,
  p_registrar_retorno_balones boolean,
  p_fecha_llegada_almacen date,
  p_lote character varying,
  p_fecha_vencimiento_lote date,
  p_fecha_prueba_hidrostatica date,
  p_serie_guia_ingreso character varying,
  p_numero_guia_ingreso character varying,
  p_fecha_vencimiento_cxp date,
  p_cuotas_cxp jsonb,
  p_id_medio_pago integer,
  p_id_cuenta_bancaria integer,
  p_numero_operacion character varying,
  p_porcentaje_igv numeric,
  p_fecha_emision date
);

DROP FUNCTION IF EXISTS public.com_crear_compra (
  p_id_tipo_comprobante integer,
  p_serie character varying,
  p_numero character varying,
  p_fecha date,
  p_id_proveedor integer,
  p_id_almacen integer,
  p_detalles jsonb,
  p_id_comprobante_referencia integer,
  p_id_doc_salida integer,
  p_id_tipo_registro integer,
  p_id_categoria_gasto integer,
  p_id_sucursal integer,
  p_id_moneda integer,
  p_id_condicion_pago integer,
  p_declarar_sunat boolean,
  p_glosa character varying,
  p_id_usuario_auditoria integer,
  p_registrar_retorno_balones boolean,
  p_fecha_llegada_almacen date,
  p_lote character varying,
  p_fecha_vencimiento_lote date,
  p_fecha_prueba_hidrostatica date,
  p_serie_guia_ingreso character varying,
  p_numero_guia_ingreso character varying,
  p_fecha_vencimiento_cxp date,
  p_cuotas_cxp jsonb,
  p_id_medio_pago integer,
  p_id_cuenta_bancaria integer,
  p_numero_operacion character varying,
  p_porcentaje_igv numeric,
  p_fecha_emision date,
  p_balones_cubiertos integer[],
  p_balones_llegados integer[]
);

DROP FUNCTION IF EXISTS public.com_crear_compra (
  p_id_tipo_comprobante integer,
  p_serie character varying,
  p_numero character varying,
  p_fecha date,
  p_id_proveedor integer,
  p_id_almacen integer,
  p_detalles jsonb,
  p_id_comprobante_referencia integer,
  p_id_doc_salida integer,
  p_id_tipo_registro integer,
  p_id_categoria_gasto integer,
  p_id_sucursal integer,
  p_id_moneda integer,
  p_id_condicion_pago integer,
  p_declarar_sunat boolean,
  p_glosa character varying,
  p_id_usuario_auditoria integer,
  p_registrar_retorno_balones boolean,
  p_fecha_llegada_almacen date,
  p_lote character varying,
  p_fecha_vencimiento_lote date,
  p_fecha_prueba_hidrostatica date,
  p_serie_guia_ingreso character varying,
  p_numero_guia_ingreso character varying,
  p_fecha_vencimiento_cxp date,
  p_cuotas_cxp jsonb,
  p_id_medio_pago integer,
  p_id_cuenta_bancaria integer,
  p_numero_operacion character varying,
  p_porcentaje_igv numeric,
  p_fecha_emision date,
  p_balones_cubiertos integer[],
  p_balones_llegados integer[],
  p_gas_llegados jsonb
);

CREATE OR REPLACE FUNCTION public.com_crear_compra (
  p_id_tipo_comprobante integer,
  p_serie character varying,
  p_numero character varying,
  p_fecha date,
  p_id_proveedor integer,
  p_id_almacen integer,
  p_detalles jsonb,
  p_id_comprobante_referencia integer DEFAULT NULL::integer,
  p_id_doc_salida integer DEFAULT NULL::integer,
  p_id_tipo_registro integer DEFAULT NULL::integer,
  p_id_categoria_gasto integer DEFAULT NULL::integer,
  p_id_sucursal integer DEFAULT NULL::integer,
  p_id_moneda integer DEFAULT NULL::integer,
  p_id_condicion_pago integer DEFAULT NULL::integer,
  p_declarar_sunat boolean DEFAULT FALSE,
  p_glosa character varying DEFAULT NULL::character varying,
  p_id_usuario_auditoria integer DEFAULT NULL::integer,
  p_registrar_retorno_balones boolean DEFAULT FALSE,
  p_fecha_llegada_almacen date DEFAULT NULL::date,
  p_lote character varying DEFAULT NULL::character varying,
  p_fecha_vencimiento_lote date DEFAULT NULL::date,
  p_fecha_prueba_hidrostatica date DEFAULT NULL::date,
  p_serie_guia_ingreso character varying DEFAULT NULL::character varying,
  p_numero_guia_ingreso character varying DEFAULT NULL::character varying,
  p_fecha_vencimiento_cxp date DEFAULT NULL::date,
  p_cuotas_cxp jsonb DEFAULT NULL::jsonb,
  p_id_medio_pago integer DEFAULT NULL::integer,
  p_id_cuenta_bancaria integer DEFAULT NULL::integer,
  p_numero_operacion character varying DEFAULT NULL::character varying,
  p_porcentaje_igv numeric DEFAULT 18,
  p_fecha_emision date DEFAULT NULL::date,
  -- Recarga en planta externa. Cilindros que cubre este comprobante (NULL = todos los que aún no tienen
  -- uno) y cilindros que llegaron, estén o no en el comprobante (NULL = todos los que siguen en planta).
  p_balones_cubiertos integer[] DEFAULT NULL::integer[],
  p_balones_llegados integer[] DEFAULT NULL::integer[],
  -- [{id_balon, cantidad}]: gas que trajo cada cilindro que llegó y no está en este comprobante.
  p_gas_llegados jsonb DEFAULT NULL::jsonb
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_compra           INTEGER;
    v_link_planta         JSON;
    v_id_detalle          INTEGER;
    v_item                INTEGER := 0;
    v_linea               JSONB;
    v_id_producto         INTEGER;
    v_id_almacen_compra   INTEGER;
    v_id_almacen_linea    INTEGER;
    v_cantidad            NUMERIC(12,4);
    v_precio_unitario     NUMERIC(12,6);
    v_afecta_stock        BOOLEAN;
    v_es_gas              BOOLEAN;
    v_importe             NUMERIC(12,4);
    v_total_bruto         NUMERIC(12,4) := 0;
    v_porcentaje_igv      NUMERIC(5,2);
    v_tasa_igv            NUMERIC(7,4);
    v_base_imponible      NUMERIC(12,4);
    v_igv_calculado       NUMERIC(12,4);
    v_id_tipo_ingreso     INTEGER;
    v_id_tipo_doc_ref     INTEGER;
    v_result_movimiento   JSON;
    v_descripcion_linea   VARCHAR;
    v_ref_estado          INTEGER;
    v_ref_serie           VARCHAR;
    v_ref_numero          VARCHAR;
    v_glosa_final         VARCHAR;
    v_orden               RECORD;
    v_registrar_retorno   BOOLEAN;
    v_cubiertos           INTEGER[];
    v_fecha_llegada       DATE;
    v_lote                VARCHAR;
    v_fecha_venc_lote     DATE;
    v_fecha_ph            DATE;
    v_err_pago            TEXT;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_fecha IS NULL THEN
        RETURN json_build_object('error', 'La fecha de gasto es obligatoria', 'registro', NULL);
    END IF;

    IF p_id_proveedor IS NULL THEN
        RETURN json_build_object('error', 'El proveedor es obligatorio', 'registro', NULL);
    END IF;

    IF p_fecha_emision IS NOT NULL AND p_fecha_emision > CURRENT_DATE THEN
        RETURN json_build_object('error', 'La fecha de emisión no puede ser posterior a hoy', 'registro', NULL);
    END IF;

    v_porcentaje_igv := ROUND(COALESCE(p_porcentaje_igv, 18), 2);
    IF v_porcentaje_igv < 0 OR v_porcentaje_igv > 100 THEN
        RETURN json_build_object('error', 'El porcentaje de IGV debe estar entre 0 y 100', 'registro', NULL);
    END IF;
    v_tasa_igv := v_porcentaje_igv / 100;

    IF fin_medio_pago_flag(p_id_medio_pago, 'ES_CREDITO') THEN
        RETURN json_build_object('error', 'El medio de pago de la compra no puede ser crédito: para una compra al crédito elige la condición de pago.', 'registro', NULL);
    END IF;

    v_err_pago := fin_validar_cuenta_medio_pago(p_id_medio_pago, p_id_cuenta_bancaria);
    IF v_err_pago IS NOT NULL THEN
        RETURN json_build_object('error', v_err_pago, 'registro', NULL);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM cli_clientes WHERE id = p_id_proveedor AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'El proveedor indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM gen_almacen WHERE id = p_id_almacen AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'El almacén (por defecto) indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    IF p_detalles IS NOT NULL AND jsonb_typeof(p_detalles) IS DISTINCT FROM 'array' THEN
        RETURN json_build_object('error', 'El detalle de productos debe ser un arreglo JSON', 'registro', NULL);
    END IF;

    v_glosa_final := p_glosa;
    IF p_id_comprobante_referencia IS NOT NULL THEN
        SELECT estado, serie, numero INTO v_ref_estado, v_ref_serie, v_ref_numero
        FROM com_comprobante_compra
        WHERE id = p_id_comprobante_referencia;

        IF v_ref_estado IS NULL THEN
            RETURN json_build_object('error', 'La compra de referencia indicada no existe', 'registro', NULL);
        END IF;

        IF v_ref_estado <> 0 THEN
            RETURN json_build_object(
                'error', 'La compra de referencia debe estar anulada antes de registrar la corrección (serie ' || v_ref_serie || '-' || v_ref_numero || ' sigue activa)',
                'registro', NULL
            );
        END IF;

        IF v_glosa_final IS NULL THEN
            v_glosa_final := 'Corrige compra anulada ' || v_ref_serie || '-' || v_ref_numero;
        END IF;
    END IF;

    IF p_id_doc_salida IS NOT NULL THEN
        SELECT
            rp.id,
            rp.id_proveedor,
            rp.id_almacen,
            rp.lote,
            rp.fecha_vencimiento_lote,
            rp.fecha_prueba_hidrostatica,
            rp.fecha_llegada_almacen,
            rp.id_lote_protocolo,
            est.nombre AS estado_ciclo,
            tor.nombre AS tipo_orden
        INTO v_orden
        FROM doc_salida rp
        JOIN gen_lista_opciones est ON est.id = rp.id_estado_ciclo
        JOIN gen_lista_opciones tor ON tor.id = rp.id_tipo_orden
        WHERE rp.id = p_id_doc_salida AND rp.estado = 1
        FOR UPDATE OF rp;

        IF NOT FOUND THEN
            RETURN json_build_object('error', 'La orden de recarga en planta externa indicada no existe o está inactiva', 'registro', NULL);
        END IF;

        IF v_orden.tipo_orden <> 'RECARGA_PLANTA_EXTERNA' THEN
            RETURN json_build_object('error', 'El documento indicado no es una orden de recarga en planta externa', 'registro', NULL);
        END IF;

        IF v_orden.estado_ciclo NOT IN ('GENERADA', 'EMITIDA_SUNAT') THEN
            RETURN json_build_object(
                'error', CASE
                    WHEN v_orden.estado_ciclo = 'ANULADA' THEN 'La orden de recarga indicada está anulada'
                    ELSE 'La orden de recarga aún está en borrador: genérala antes de registrar su factura'
                END,
                'registro', NULL
            );
        END IF;

        -- Con el reparto sin terminar los cilindros aún van camino a la planta.
        SELECT r.aviso || ' para poder guardar la compra' INTO v_err_pago
        FROM age_reparto_activo_orden(p_id_doc_salida) r;
        IF v_err_pago IS NOT NULL THEN
            RETURN json_build_object('error', v_err_pago, 'registro', NULL);
        END IF;

        IF p_balones_cubiertos IS NULL THEN
            SELECT array_agg(c.id_balon ORDER BY c.item) INTO v_cubiertos
            FROM bal_cilindros_recarga_planta(p_id_doc_salida) c
            WHERE c.id_comprobante_compra IS NULL;

            IF v_cubiertos IS NULL THEN
                RETURN json_build_object(
                    'error', 'Todos los cilindros de la orden de recarga ya tienen comprobante de compra',
                    'registro', NULL
                );
            END IF;
        ELSE
            SELECT array_agg(DISTINCT x) INTO v_cubiertos FROM unnest(p_balones_cubiertos) x WHERE x IS NOT NULL;

            v_err_pago := com_validar_cilindros_compra(p_id_doc_salida, v_cubiertos);
            IF v_err_pago IS NOT NULL THEN
                RETURN json_build_object('error', v_err_pago, 'registro', NULL);
            END IF;
        END IF;

        IF v_orden.id_proveedor IS NOT NULL
           AND p_id_proveedor IS NOT NULL
           AND v_orden.id_proveedor <> p_id_proveedor
        THEN
            RETURN json_build_object('error', 'El proveedor de la compra no coincide con el de la orden de recarga', 'registro', NULL);
        END IF;
    END IF;

    IF p_detalles IS NOT NULL AND jsonb_array_length(p_detalles) > 0 THEN
        SELECT glo.id INTO v_id_tipo_ingreso
        FROM gen_lista_opciones glo
        JOIN gen_lista gl ON gl.id = glo.id_lista
        WHERE gl.nombre = 'TipoMovInv' AND glo.nombre = 'INGRESO' AND glo.estado = 1;

        SELECT glo.id INTO v_id_tipo_doc_ref
        FROM gen_lista_opciones glo
        JOIN gen_lista gl ON gl.id = glo.id_lista
        WHERE gl.nombre = 'TipoDocumentoRef' AND glo.nombre = 'COMPRA' AND glo.estado = 1;

        IF v_id_tipo_ingreso IS NULL OR v_id_tipo_doc_ref IS NULL THEN
            RAISE EXCEPTION 'Faltan configurar las opciones INGRESO (TipoMovInv) o COMPRA (TipoDocumentoRef) en gen_lista_opciones';
        END IF;
    END IF;

    INSERT INTO com_comprobante_compra (
        id_tipo_comprobante, serie, numero, fecha, id_proveedor,
        id_tipo_registro, id_categoria_gasto, id_sucursal, id_almacen,
        id_moneda, id_condicion_pago, sub_total, igv, total_importe,
        declarar_sunat, glosa, id_comprobante_referencia, id_doc_salida,
        id_medio_pago, id_cuenta_bancaria, numero_operacion, porcentaje_igv,
        fecha_emision, id_usuario_creacion, id_usuario_modificacion
    ) VALUES (
        p_id_tipo_comprobante, NULLIF(TRIM(p_serie), ''), NULLIF(TRIM(p_numero), ''), p_fecha, p_id_proveedor,
        p_id_tipo_registro, p_id_categoria_gasto, p_id_sucursal, p_id_almacen,
        p_id_moneda, p_id_condicion_pago, 0, 0, 0,
        p_declarar_sunat, v_glosa_final, p_id_comprobante_referencia, p_id_doc_salida,
        p_id_medio_pago, p_id_cuenta_bancaria, NULLIF(TRIM(p_numero_operacion), ''), v_porcentaje_igv,
        p_fecha_emision, p_id_usuario_auditoria, p_id_usuario_auditoria
    )
    RETURNING id INTO v_id_compra;

    FOR v_linea IN SELECT * FROM jsonb_array_elements(COALESCE(p_detalles, '[]'::JSONB))
    LOOP
        v_item := v_item + 1;

        v_id_producto := (v_linea->>'id_producto')::INTEGER;
        v_cantidad := (v_linea->>'cantidad')::NUMERIC;
        v_precio_unitario := COALESCE((v_linea->>'precio_unitario')::NUMERIC, 0);
        v_id_almacen_linea := COALESCE((v_linea->>'id_almacen')::INTEGER, p_id_almacen);

        IF v_id_producto IS NULL THEN
            RAISE EXCEPTION 'La línea % no tiene id_producto', v_item;
        END IF;

        IF v_cantidad IS NULL OR v_cantidad <= 0 THEN
            RAISE EXCEPTION 'La cantidad de la línea % debe ser mayor a cero', v_item;
        END IF;

        IF NOT EXISTS (SELECT 1 FROM gen_almacen WHERE id = v_id_almacen_linea AND estado = 1) THEN
            RAISE EXCEPTION 'El almacén id=% de la línea % no existe o está inactivo', v_id_almacen_linea, v_item;
        END IF;

        SELECT afecta_stock, COALESCE(es_gas, FALSE)
        INTO v_afecta_stock, v_es_gas
        FROM pro_producto
        WHERE id = v_id_producto AND estado = 1;

        IF v_afecta_stock IS NULL THEN
            RAISE EXCEPTION 'El producto id=% de la línea % no existe o está inactivo', v_id_producto, v_item;
        END IF;

        IF v_linea ? 'afecta_stock' AND jsonb_typeof(v_linea->'afecta_stock') <> 'null' THEN
            v_afecta_stock := COALESCE((v_linea->>'afecta_stock')::BOOLEAN, v_afecta_stock);
        END IF;

        IF p_id_doc_salida IS NOT NULL AND v_es_gas THEN
            v_afecta_stock := FALSE;
        END IF;

        v_importe := v_cantidad * v_precio_unitario;
        v_total_bruto := v_total_bruto + v_importe;

        v_descripcion_linea := v_linea->>'descripcion';
        IF v_descripcion_linea IS NULL THEN
            SELECT nombre INTO v_descripcion_linea FROM pro_producto WHERE id = v_id_producto;
        END IF;

        INSERT INTO com_comprobante_compra_detalle (
            id_comprobante, item, id_clasificacion_gasto, id_producto, descripcion,
            id_unidad_medida, id_almacen, cantidad, precio_unitario, importe,
            afecta_stock, id_usuario_creacion, id_usuario_modificacion
        ) VALUES (
            v_id_compra, v_item,
            (v_linea->>'id_clasificacion_gasto')::INTEGER,
            v_id_producto,
            v_descripcion_linea,
            (v_linea->>'id_unidad_medida')::INTEGER,
            v_id_almacen_linea,
            v_cantidad, v_precio_unitario, v_importe,
            v_afecta_stock, p_id_usuario_auditoria, p_id_usuario_auditoria
        )
        RETURNING id INTO v_id_detalle;

        IF v_afecta_stock THEN
            v_result_movimiento := inv_registrar_movimiento(
                p_naturaleza                => 'PRODUCTO',
                p_codigo_tipo_movimiento    => 'INGRESO',
                p_fecha                     => p_fecha,
                p_id_producto               => v_id_producto,
                p_id_balon                  => NULL,
                p_cantidad                  => v_cantidad,
                p_id_almacen_origen         => v_id_almacen_linea,
                p_id_almacen_destino        => NULL,
                p_id_cliente                => NULL,
                p_codigo_tipo_documento_origen => 'COMPRA',
                p_id_documento_origen       => v_id_compra,
                p_id_documento_detalle      => v_id_detalle,
                p_glosa                     => 'Ingreso por compra ' || COALESCE(NULLIF(TRIM(p_serie), '') || '-' || NULLIF(TRIM(p_numero), ''), '#' || v_id_compra),
                p_id_usuario_auditoria      => p_id_usuario_auditoria
            );

            IF (v_result_movimiento->>'error') IS NOT NULL THEN
                RAISE EXCEPTION '%', v_result_movimiento->>'error';
            END IF;
        END IF;

    END LOOP;

    v_base_imponible := ROUND(v_total_bruto / (1 + v_tasa_igv), 4);
    v_igv_calculado := v_total_bruto - v_base_imponible;

    UPDATE com_comprobante_compra
    SET sub_total = v_base_imponible,
        igv = v_igv_calculado,
        total_importe = v_total_bruto,
        afecta_inventario = EXISTS (
            SELECT 1
            FROM com_comprobante_compra_detalle
            WHERE id_comprobante = v_id_compra
              AND afecta_stock = TRUE
              AND estado = 1
        )
    WHERE id = v_id_compra;

    v_id_almacen_compra := p_id_almacen;

    IF p_id_doc_salida IS NOT NULL THEN
        v_registrar_retorno := COALESCE(p_registrar_retorno_balones, FALSE);

        v_lote := COALESCE(NULLIF(TRIM(p_lote), ''), NULLIF(TRIM(v_orden.lote), ''));
        v_fecha_venc_lote := COALESCE(p_fecha_vencimiento_lote, v_orden.fecha_vencimiento_lote);
        v_fecha_ph := COALESCE(p_fecha_prueba_hidrostatica, v_orden.fecha_prueba_hidrostatica);

        UPDATE doc_salida_detalle
        SET id_comprobante_compra = v_id_compra,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_doc_salida = p_id_doc_salida
          AND estado = 1
          AND id_balon = ANY (v_cubiertos);

        v_err_pago := com_validar_gas_ingresado_compra(v_id_compra);
        IF v_err_pago IS NOT NULL THEN
            RAISE EXCEPTION '%', v_err_pago;
        END IF;

        -- Marcar el retorno sin nada pendiente de llegar no es un error: solo se vincula la compra.
        v_registrar_retorno := v_registrar_retorno
            AND COALESCE(cardinality(p_balones_llegados), 1) > 0
            AND (
                p_balones_llegados IS NOT NULL
                OR EXISTS (SELECT 1 FROM bal_cilindros_recarga_planta(p_id_doc_salida) c WHERE NOT c.llego)
            );
        v_fecha_llegada := CASE WHEN v_registrar_retorno THEN COALESCE(p_fecha_llegada_almacen, p_fecha) END;

        UPDATE doc_salida
        SET id_comprobante_compra   = v_id_compra,
            id_almacen_retorno      = CASE
                WHEN v_registrar_retorno THEN COALESCE(p_id_almacen, id_almacen_retorno)
                ELSE id_almacen_retorno
            END,
            serie_guia_ingreso      = COALESCE(NULLIF(TRIM(p_serie_guia_ingreso), ''), serie_guia_ingreso),
            numero_guia_ingreso     = COALESCE(NULLIF(TRIM(p_numero_guia_ingreso), ''), numero_guia_ingreso),
            fecha_llegada_almacen   = COALESCE(v_fecha_llegada, fecha_llegada_almacen),
            fecha_retorno           = COALESCE(v_fecha_llegada, fecha_retorno),
            lote                    = COALESCE(v_lote, lote),
            fecha_vencimiento_lote  = COALESCE(v_fecha_venc_lote, fecha_vencimiento_lote),
            fecha_prueba_hidrostatica = COALESCE(v_fecha_ph, fecha_prueba_hidrostatica),
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion      = NOW()
        WHERE id = p_id_doc_salida AND estado = 1;

        IF v_registrar_retorno THEN
            v_link_planta := bal_finalizar_recarga_planta(
                p_id_recarga_planta        => p_id_doc_salida,
                p_id_comprobante_compra    => v_id_compra,
                p_fecha_llegada_almacen    => v_fecha_llegada,
                p_id_almacen               => COALESCE(p_id_almacen, v_id_almacen_compra),
                p_id_proveedor             => p_id_proveedor,
                p_guardar_balones_almacen  => TRUE,
                p_lote                     => v_lote,
                p_fecha_vencimiento_lote   => v_fecha_venc_lote,
                p_fecha_prueba_hidrostatica => p_fecha_prueba_hidrostatica,
                p_id_usuario_auditoria     => p_id_usuario_auditoria,
                p_balones                  => p_balones_llegados,
                p_serie_guia_ingreso       => p_serie_guia_ingreso,
                p_numero_guia_ingreso      => p_numero_guia_ingreso,
                p_gas_llegados             => p_gas_llegados
            );

            IF v_link_planta->>'error' IS NOT NULL THEN
                RAISE EXCEPTION '%', v_link_planta->>'error';
            END IF;
        ELSE
            PERFORM bal_sincronizar_gas_retorno_planta(p_id_doc_salida, p_id_usuario_auditoria);
        END IF;
    END IF;

    PERFORM com_generar_cxp_compra(
        v_id_compra,
        p_id_usuario_auditoria,
        p_fecha_vencimiento_cxp,
        p_cuotas_cxp
    );

    IF EXISTS (
        SELECT 1 FROM fin_cuenta fc
        WHERE fc.id_comprobante_compra = v_id_compra AND fc.estado = 1
    ) THEN
        UPDATE com_comprobante_compra
        SET id_medio_pago = NULL, id_cuenta_bancaria = NULL, numero_operacion = NULL
        WHERE id = v_id_compra;
    ELSIF p_id_medio_pago IS NULL AND v_total_bruto > 0 THEN
        RAISE EXCEPTION 'Indica el medio de pago: una compra al contado se paga en el momento (efectivo, Yape, transferencia...).';
    END IF;

    v_err_pago := com_assert_caja_compra(NULL, com_pago_caja_compra(v_id_compra));
    IF v_err_pago IS NOT NULL THEN
        RAISE EXCEPTION '%', v_err_pago;
    END IF;

    PERFORM com_refrescar_caja_compra(
        NULL, com_pago_caja_compra(v_id_compra),
        'Se registró ' || com_describir_compra(v_id_compra),
        p_id_usuario_auditoria
    );

    RETURN com_obtener_compra(v_id_compra);
END;
$function$;

-- Anula una compra y revierte solo los movimientos que ella generó
DROP FUNCTION IF EXISTS public.com_anular_compra (
  p_id_comprobante integer,
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.com_anular_compra (
  p_id_comprobante integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_detalle             RECORD;
    v_id_almacen_default  INTEGER;
    v_serie               VARCHAR;
    v_numero              VARCHAR;
    v_result_movimiento   JSON;
    v_stock_actual        NUMERIC(12,4);
    v_faltantes           TEXT := '';
    v_nombre_producto     VARCHAR;
    v_nombre_almacen      VARCHAR;
    v_orden               RECORD;
    v_hay_pagos_cxp       BOOLEAN;
    v_id_cuenta_padre     INTEGER;
    v_id_tipo_doc_compra  INTEGER;
    v_id_tipo_entrada_compra INTEGER;
    v_ids_balones_compra  INTEGER[];
    v_balon_ocupado       RECORD;
    v_err_caja            TEXT;
    v_pago_caja           JSONB;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT id_almacen, serie, numero
    INTO v_id_almacen_default, v_serie, v_numero
    FROM com_comprobante_compra
    WHERE id = p_id_comprobante AND estado = 1
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id_comprobante);
    END IF;

    v_pago_caja := com_pago_caja_compra(p_id_comprobante);
    v_err_caja := com_assert_caja_compra(v_pago_caja, NULL);
    IF v_err_caja IS NOT NULL THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id_comprobante, 'error', v_err_caja);
    END IF;

    SELECT EXISTS (
        SELECT 1
        FROM fin_pago p
        JOIN fin_cuenta c ON c.id = p.id_cuenta
        WHERE p.estado = 1
          AND c.estado = 1
          AND (
              c.id_comprobante_compra = p_id_comprobante
              OR c.id_cuenta_padre IN (
                  SELECT fc.id
                  FROM fin_cuenta fc
                  WHERE fc.id_comprobante_compra = p_id_comprobante
                    AND fc.estado = 1
                    AND fc.id_cuenta_padre IS NULL
              )
          )
    ) INTO v_hay_pagos_cxp;

    IF v_hay_pagos_cxp THEN
        RETURN json_build_object(
            'eliminado', FALSE,
            'id', p_id_comprobante,
            'error', 'No se puede anular: la cuenta por pagar vinculada tiene pagos registrados. Anule primero los pagos en Finanzas.'
        );
    END IF;

    SELECT lo.id INTO v_id_tipo_doc_compra
    FROM gen_lista_opciones lo
    JOIN gen_lista gl ON gl.id = lo.id_lista
    WHERE gl.nombre = 'TipoDocumentoRef' AND lo.nombre = 'COMPRA' AND lo.estado = 1
    LIMIT 1;

    SELECT lo.id INTO v_id_tipo_entrada_compra
    FROM gen_lista_opciones lo
    JOIN gen_lista gl ON gl.id = lo.id_lista
    WHERE gl.nombre = 'TipoMovInvUnificado' AND lo.nombre = 'ENTRADA_COMPRA' AND lo.estado = 1
    LIMIT 1;

    SELECT COALESCE(array_agg(DISTINCT m.id_balon) FILTER (WHERE m.id_balon IS NOT NULL), ARRAY[]::INTEGER[])
    INTO v_ids_balones_compra
    FROM inv_movimiento m
    WHERE m.estado = 1
      AND m.naturaleza = 'BALON'
      AND m.id_tipo_documento_origen = v_id_tipo_doc_compra
      AND m.id_documento_origen = p_id_comprobante
      AND (v_id_tipo_entrada_compra IS NULL OR m.id_tipo_movimiento = v_id_tipo_entrada_compra);

    IF cardinality(v_ids_balones_compra) > 0 THEN
        SELECT b.codigo_balon, COALESCE(eb.nombre, 'sin estado') AS estado_balon
        INTO v_balon_ocupado
        FROM bal_balon b
        LEFT JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
        WHERE b.id = ANY (v_ids_balones_compra)
          AND b.estado = 1
          AND COALESCE(eb.nombre, '') <> 'DISPONIBLE'
        LIMIT 1;

        IF FOUND THEN
            RETURN json_build_object(
                'eliminado', FALSE, 'id', p_id_comprobante,
                'error', format(
                    'No se puede anular: el cilindro %s comprado con esta factura ya no está disponible en almacén (estado %s).',
                    v_balon_ocupado.codigo_balon, v_balon_ocupado.estado_balon
                )
            );
        END IF;
    END IF;

    FOR v_detalle IN
        WITH ingresos AS (
            SELECT
                d.id_producto,
                COALESCE(d.id_almacen, v_id_almacen_default) AS id_almacen,
                d.cantidad
            FROM com_comprobante_compra_detalle d
            WHERE d.id_comprobante = p_id_comprobante
              AND d.afecta_stock = TRUE
              AND d.estado = 1

            UNION ALL

            SELECT
                m.id_producto,
                CASE
                    WHEN m.naturaleza = 'PRODUCTO' THEN m.id_almacen_origen
                    ELSE COALESCE(m.id_almacen_destino, m.id_almacen_origen)
                END AS id_almacen,
                m.cantidad
            FROM inv_movimiento m
            WHERE m.estado = 1
              AND m.id_producto IS NOT NULL
              AND m.stock_anterior IS NOT NULL
              AND m.stock_nuevo IS NOT NULL
              AND m.stock_nuevo >= m.stock_anterior
              AND v_id_tipo_doc_compra IS NOT NULL
              AND m.id_tipo_documento_origen = v_id_tipo_doc_compra
              AND m.id_documento_origen = p_id_comprobante
              -- El gas de una recarga en planta lo valida bal_sincronizar_gas_retorno_planta por saldo final.
              AND NOT EXISTS (
                  SELECT 1 FROM gen_lista_opciones lo
                  WHERE lo.id = m.id_tipo_movimiento AND lo.nombre = 'ENTRADA_PLANTA_EXTERNA'
              )
              AND NOT (
                  m.naturaleza = 'PRODUCTO'
                  AND EXISTS (
                      SELECT 1 FROM gen_lista_opciones lo
                      WHERE lo.id = m.id_tipo_movimiento
                        AND UPPER(lo.nombre) = 'TRASLADO'
                  )
              )
              AND NOT (
                  m.naturaleza = 'PRODUCTO'
                  AND m.id_documento_detalle IN (
                      SELECT d2.id FROM com_comprobante_compra_detalle d2
                      WHERE d2.id_comprobante = p_id_comprobante
                        AND d2.afecta_stock = TRUE
                        AND d2.estado = 1
                  )
              )
        )
        SELECT id_producto, id_almacen, SUM(cantidad) AS cantidad
        FROM ingresos
        WHERE id_producto IS NOT NULL AND id_almacen IS NOT NULL
        GROUP BY id_producto, id_almacen
    LOOP
        SELECT stock INTO v_stock_actual
        FROM pro_stock
        WHERE id_producto = v_detalle.id_producto
          AND id_almacen = v_detalle.id_almacen
          AND estado = 1
        FOR UPDATE;

        v_stock_actual := COALESCE(v_stock_actual, 0);

        IF v_stock_actual < v_detalle.cantidad THEN
            SELECT nombre INTO v_nombre_producto FROM pro_producto WHERE id = v_detalle.id_producto;
            SELECT nombre INTO v_nombre_almacen FROM gen_almacen WHERE id = v_detalle.id_almacen;

            v_faltantes := v_faltantes || format(
                E'\n- %s en %s: a revertir %s, disponible %s, falta %s',
                v_nombre_producto, v_nombre_almacen,
                v_detalle.cantidad, v_stock_actual, (v_detalle.cantidad - v_stock_actual)
            );
        END IF;
    END LOOP;

    IF v_faltantes <> '' THEN
        RETURN json_build_object(
            'eliminado', FALSE, 'id', p_id_comprobante,
            'error', 'No se puede anular: el stock ya fue consumido por ventas u otros movimientos posteriores. Regularice el inventario antes de anular.' || v_faltantes
        );
    END IF;

    UPDATE com_comprobante_compra
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id_comprobante;

    UPDATE com_comprobante_compra_detalle
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_comprobante = p_id_comprobante;

    -- Recarga en planta externa: libera solo los cilindros de esta compra. Los que ya llegaron
    -- conservan su gas como provisional; las demás compras de la guía no se tocan.
    FOR v_orden IN
        SELECT d.id
        FROM doc_salida d
        WHERE d.estado = 1
          AND (
              d.id = (SELECT c.id_doc_salida FROM com_comprobante_compra c WHERE c.id = p_id_comprobante)
              OR d.id_comprobante_compra = p_id_comprobante
          )
        FOR UPDATE
    LOOP
        UPDATE doc_salida_detalle
        SET id_comprobante_compra = NULL,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_doc_salida = v_orden.id AND id_comprobante_compra = p_id_comprobante;

        PERFORM bal_refrescar_cabecera_recarga_planta(v_orden.id, p_id_usuario_auditoria);
        PERFORM bal_sincronizar_gas_retorno_planta(v_orden.id, p_id_usuario_auditoria);
    END LOOP;

    v_result_movimiento := inv_revertir_por_documento(
        'COMPRA',
        p_id_comprobante,
        p_id_usuario_auditoria
    );
    IF (v_result_movimiento->>'error') IS NOT NULL THEN
        RAISE EXCEPTION 'No se pudo anular: %', v_result_movimiento->>'error';
    END IF;

    IF cardinality(v_ids_balones_compra) > 0 THEN
        UPDATE bal_balon
        SET estado = 0,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id = ANY (v_ids_balones_compra)
          AND estado = 1;
    END IF;

    UPDATE bal_movimiento_recarga
    SET
        id_comprobante_compra = NULL,
        serie_factura = NULL,
        numero_factura = NULL,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_comprobante_compra = p_id_comprobante
      AND estado = 1;

    FOR v_id_cuenta_padre IN
        SELECT fc.id
        FROM fin_cuenta fc
        WHERE fc.id_comprobante_compra = p_id_comprobante
          AND fc.estado = 1
          AND fc.id_cuenta_padre IS NULL
    LOOP
        UPDATE fin_cuenta
        SET estado = 0,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id = v_id_cuenta_padre
           OR id_cuenta_padre = v_id_cuenta_padre;
    END LOOP;

    PERFORM com_refrescar_caja_compra(
        v_pago_caja, NULL,
        'Se anuló ' || com_describir_compra(p_id_comprobante),
        p_id_usuario_auditoria
    );

    RETURN json_build_object('eliminado', TRUE, 'id', p_id_comprobante);
END;
$function$;

-- Crea compra detalle
DROP FUNCTION IF EXISTS public.com_crear_compra_detalle (
  p_id_comprobante integer,
  p_id_producto integer,
  p_cantidad numeric,
  p_precio_unitario numeric,
  p_id_clasificacion_gasto integer,
  p_descripcion character varying,
  p_id_unidad_medida integer,
  p_id_almacen integer,
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.com_crear_compra_detalle (
  p_id_comprobante integer,
  p_id_producto integer,
  p_cantidad numeric,
  p_precio_unitario numeric DEFAULT 0,
  p_id_clasificacion_gasto integer DEFAULT NULL::integer,
  p_descripcion character varying DEFAULT NULL::character varying,
  p_id_unidad_medida integer DEFAULT NULL::integer,
  p_id_almacen integer DEFAULT NULL::integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_detalle          INTEGER;
    v_item                INTEGER;
    v_afecta_stock        BOOLEAN;
    v_es_gas              BOOLEAN;
    v_id_doc_salida       INTEGER;
    v_id_almacen_cabecera INTEGER;
    v_id_almacen_linea    INTEGER;
    v_fecha               DATE;
    v_serie               VARCHAR;
    v_numero              VARCHAR;
    v_importe             NUMERIC(12,4);
    v_result_movimiento   JSON;
    v_descripcion_linea   VARCHAR;
    v_rechazo             TEXT;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_cantidad IS NULL OR p_cantidad <= 0 THEN
        RETURN json_build_object('error', 'La cantidad debe ser mayor a cero', 'registro', NULL);
    END IF;

    SELECT id_almacen, fecha, serie, numero, id_doc_salida
    INTO v_id_almacen_cabecera, v_fecha, v_serie, v_numero, v_id_doc_salida
    FROM com_comprobante_compra
    WHERE id = p_id_comprobante AND estado = 1
    FOR UPDATE;

    IF v_id_almacen_cabecera IS NULL THEN
        RETURN json_build_object('error', 'La compra indicada no existe o está anulada', 'registro', NULL);
    END IF;

    SELECT afecta_stock, COALESCE(es_gas, FALSE)
    INTO v_afecta_stock, v_es_gas
    FROM pro_producto
    WHERE id = p_id_producto AND estado = 1;

    IF v_afecta_stock IS NULL THEN
        RETURN json_build_object('error', 'El producto indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    IF v_id_doc_salida IS NOT NULL AND v_es_gas THEN
        v_afecta_stock := FALSE;
    END IF;

    v_id_almacen_linea := COALESCE(p_id_almacen, v_id_almacen_cabecera);

    IF NOT EXISTS (SELECT 1 FROM gen_almacen WHERE id = v_id_almacen_linea AND estado = 1) THEN
        RETURN json_build_object('error', 'El almacén indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    SELECT COALESCE(MAX(item), 0) + 1 INTO v_item
    FROM com_comprobante_compra_detalle
    WHERE id_comprobante = p_id_comprobante;

    v_importe := p_cantidad * p_precio_unitario;

    v_descripcion_linea := p_descripcion;
    IF v_descripcion_linea IS NULL THEN
        SELECT nombre INTO v_descripcion_linea FROM pro_producto WHERE id = p_id_producto;
    END IF;

    INSERT INTO com_comprobante_compra_detalle (
        id_comprobante, item, id_clasificacion_gasto, id_producto, descripcion,
        id_unidad_medida, id_almacen, cantidad, precio_unitario, importe,
        afecta_stock, id_usuario_creacion, id_usuario_modificacion
    ) VALUES (
        p_id_comprobante, v_item, p_id_clasificacion_gasto, p_id_producto, v_descripcion_linea,
        p_id_unidad_medida, v_id_almacen_linea, p_cantidad, p_precio_unitario, v_importe,
        v_afecta_stock, p_id_usuario_auditoria, p_id_usuario_auditoria
    )
    RETURNING id INTO v_id_detalle;

    v_rechazo := com_validar_gas_ingresado_compra(p_id_comprobante, p_id_producto);
    IF v_rechazo IS NOT NULL THEN
        RAISE EXCEPTION '%', v_rechazo;
    END IF;

    IF v_afecta_stock THEN
        v_result_movimiento := inv_registrar_movimiento(
            p_naturaleza                => 'PRODUCTO',
            p_codigo_tipo_movimiento    => 'INGRESO',
            p_fecha                     => v_fecha,
            p_id_producto               => p_id_producto,
            p_cantidad                  => p_cantidad,
            p_id_almacen_origen         => v_id_almacen_linea,
            p_codigo_tipo_documento_origen => 'COMPRA',
            p_id_documento_origen       => p_id_comprobante,
            p_id_documento_detalle      => v_id_detalle,
            p_glosa                     => 'Ingreso por compra ' || v_serie || '-' || v_numero,
            p_id_usuario_auditoria      => p_id_usuario_auditoria
        );

        IF (v_result_movimiento->>'error') IS NOT NULL THEN
            RAISE EXCEPTION '%', v_result_movimiento->>'error';
        END IF;
    END IF;

    UPDATE com_comprobante_compra
    SET afecta_inventario = EXISTS (
            SELECT 1
            FROM com_comprobante_compra_detalle
            WHERE id_comprobante = p_id_comprobante
              AND afecta_stock = TRUE
              AND estado = 1
        ),
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id_comprobante;

    -- Compra de recarga en planta externa: el gas ingresado sigue a lo facturado.
    PERFORM com_sincronizar_gas_recarga_compra(p_id_comprobante, p_id_usuario_auditoria);

    PERFORM com_recalcular_totales_compra(p_id_comprobante, p_id_usuario_auditoria);

    RETURN com_obtener_compra(p_id_comprobante);
END;
$function$;

-- Actualiza compra detalle
DROP FUNCTION IF EXISTS public.com_actualizar_compra_detalle (
  p_id_detalle integer,
  p_cantidad numeric,
  p_precio_unitario numeric,
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.com_actualizar_compra_detalle (
  p_id_detalle integer,
  p_cantidad numeric DEFAULT NULL::numeric,
  p_precio_unitario numeric DEFAULT NULL::numeric,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_detalle             RECORD;
    v_nueva_cantidad      NUMERIC(12,4);
    v_nuevo_precio        NUMERIC(12,6);
    v_delta               NUMERIC(12,4);
    v_importe             NUMERIC(12,4);
    v_result_movimiento   JSON;
    v_rechazo             TEXT;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT
        d.id,
        d.id_comprobante,
        d.id_producto,
        d.cantidad,
        d.precio_unitario,
        d.afecta_stock,
        COALESCE(d.id_almacen, c.id_almacen) AS id_almacen,
        c.fecha,
        c.serie,
        c.numero
    INTO v_detalle
    FROM com_comprobante_compra_detalle d
    JOIN com_comprobante_compra c ON c.id = d.id_comprobante
    WHERE d.id = p_id_detalle
      AND d.estado = 1
      AND c.estado = 1
    FOR UPDATE OF d, c;

    IF v_detalle.id IS NULL THEN
        RETURN json_build_object('error', 'La línea no existe o la compra está anulada', 'registro', NULL);
    END IF;

    v_nueva_cantidad := COALESCE(p_cantidad, v_detalle.cantidad);
    v_nuevo_precio := COALESCE(p_precio_unitario, v_detalle.precio_unitario);

    IF v_nueva_cantidad IS NULL OR v_nueva_cantidad <= 0 THEN
        RETURN json_build_object('error', 'La cantidad debe ser mayor a cero', 'registro', NULL);
    END IF;

    IF v_nuevo_precio IS NULL OR v_nuevo_precio < 0 THEN
        RETURN json_build_object('error', 'El precio unitario no puede ser negativo', 'registro', NULL);
    END IF;

    IF v_nueva_cantidad = v_detalle.cantidad
       AND COALESCE(v_nuevo_precio, 0) = COALESCE(v_detalle.precio_unitario, 0)
    THEN
        RETURN com_obtener_compra(v_detalle.id_comprobante);
    END IF;

    v_delta := v_nueva_cantidad - v_detalle.cantidad;

    IF v_delta <> 0 THEN
        v_rechazo := com_validar_gas_ingresado_compra(
            v_detalle.id_comprobante, v_detalle.id_producto, v_detalle.id, v_nueva_cantidad
        );
        IF v_rechazo IS NOT NULL THEN
            RETURN json_build_object('error', v_rechazo, 'registro', NULL);
        END IF;
    END IF;

    IF v_detalle.afecta_stock AND v_delta <> 0 THEN
        v_result_movimiento := inv_revertir_por_documento(
            'COMPRA',
            v_detalle.id_comprobante,
            p_id_usuario_auditoria,
            v_detalle.id
        );
        IF (v_result_movimiento->>'error') IS NOT NULL THEN
            RETURN json_build_object('error', v_result_movimiento->>'error', 'registro', NULL);
        END IF;

        v_result_movimiento := inv_registrar_movimiento(
            p_naturaleza                => 'PRODUCTO',
            p_codigo_tipo_movimiento    => 'INGRESO',
            p_fecha                     => v_detalle.fecha,
            p_id_producto               => v_detalle.id_producto,
            p_cantidad                  => v_nueva_cantidad,
            p_id_almacen_origen         => v_detalle.id_almacen,
            p_codigo_tipo_documento_origen => 'COMPRA',
            p_id_documento_origen       => v_detalle.id_comprobante,
            p_id_documento_detalle      => v_detalle.id,
            p_glosa                     => 'Ingreso por compra ' || v_detalle.serie || '-' || v_detalle.numero,
            p_id_usuario_auditoria      => p_id_usuario_auditoria
        );
        IF (v_result_movimiento->>'error') IS NOT NULL THEN
            RETURN json_build_object('error', v_result_movimiento->>'error', 'registro', NULL);
        END IF;
    END IF;

    v_importe := v_nueva_cantidad * v_nuevo_precio;

    UPDATE com_comprobante_compra_detalle
    SET cantidad = v_nueva_cantidad,
        precio_unitario = v_nuevo_precio,
        importe = v_importe,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id_detalle;

    -- Compra de recarga en planta externa: el gas ingresado sigue a lo facturado.
    PERFORM com_sincronizar_gas_recarga_compra(v_detalle.id_comprobante, p_id_usuario_auditoria);

    PERFORM com_recalcular_totales_compra(v_detalle.id_comprobante, p_id_usuario_auditoria);

    RETURN com_obtener_compra(v_detalle.id_comprobante);
END;
$function$;

-- Elimina (lógicamente) compra detalle
DROP FUNCTION IF EXISTS public.com_eliminar_compra_detalle (
  p_id_detalle integer,
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.com_eliminar_compra_detalle (
  p_id_detalle integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_detalle             RECORD;
    v_serie               VARCHAR;
    v_numero              VARCHAR;
    v_result_movimiento   JSON;
    v_rechazo             TEXT;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT
        d.id,
        d.id_comprobante,
        d.id_producto,
        d.cantidad,
        d.afecta_stock,
        COALESCE(d.id_almacen, c.id_almacen) AS id_almacen,
        c.serie,
        c.numero
    INTO v_detalle
    FROM com_comprobante_compra_detalle d
    JOIN com_comprobante_compra c ON c.id = d.id_comprobante
    WHERE d.id = p_id_detalle AND d.estado = 1 AND c.estado = 1
    FOR UPDATE OF d, c;

    IF v_detalle.id IS NULL THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id_detalle);
    END IF;

    v_rechazo := com_validar_gas_ingresado_compra(v_detalle.id_comprobante, v_detalle.id_producto, v_detalle.id, 0);
    IF v_rechazo IS NOT NULL THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id_detalle, 'error', v_rechazo);
    END IF;

    v_serie := v_detalle.serie;
    v_numero := v_detalle.numero;

    IF v_detalle.afecta_stock THEN
        v_result_movimiento := inv_revertir_por_documento(
            'COMPRA',
            v_detalle.id_comprobante,
            p_id_usuario_auditoria,
            v_detalle.id
        );

        IF (v_result_movimiento->>'error') IS NOT NULL THEN
            RETURN json_build_object(
                'eliminado', FALSE,
                'id', p_id_detalle,
                'error', v_result_movimiento->>'error'
            );
        END IF;
    END IF;

    UPDATE com_comprobante_compra_detalle
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id_detalle;

    UPDATE com_comprobante_compra
    SET afecta_inventario = EXISTS (
            SELECT 1
            FROM com_comprobante_compra_detalle
            WHERE id_comprobante = v_detalle.id_comprobante
              AND afecta_stock = TRUE
              AND estado = 1
        ),
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = v_detalle.id_comprobante;

    -- Compra de recarga en planta externa: el gas ingresado sigue a lo facturado.
    PERFORM com_sincronizar_gas_recarga_compra(v_detalle.id_comprobante, p_id_usuario_auditoria);

    PERFORM com_recalcular_totales_compra(v_detalle.id_comprobante, p_id_usuario_auditoria);

    RETURN json_build_object('eliminado', TRUE, 'id', p_id_detalle);
END;
$function$;

-- Lista salidas con filtros y paginación
DROP FUNCTION IF EXISTS public.doc_listar_salidas (
  p_busqueda character varying,
  p_limite integer,
  p_offset integer,
  p_id_tipo_orden integer,
  p_id_estado_ciclo integer,
  p_id_sucursal integer,
  p_id_almacen integer,
  p_id_cliente integer,
  p_emitido_sunat boolean,
  p_fecha_desde date,
  p_fecha_hasta date,
  p_codigo_tipo_orden character varying,
  p_sin_actividad_vigente boolean,
  p_id_proveedor integer,
  p_codigo_estado_ciclo character varying
);

DROP FUNCTION IF EXISTS public.doc_listar_salidas (
  p_busqueda character varying,
  p_limite integer,
  p_offset integer,
  p_id_tipo_orden integer,
  p_id_estado_ciclo integer,
  p_id_sucursal integer,
  p_id_almacen integer,
  p_id_cliente integer,
  p_emitido_sunat boolean,
  p_fecha_desde date,
  p_fecha_hasta date,
  p_codigo_tipo_orden character varying,
  p_sin_actividad_vigente boolean,
  p_id_proveedor integer,
  p_codigo_estado_ciclo character varying,
  p_avance_recarga character varying
);

CREATE OR REPLACE FUNCTION public.doc_listar_salidas (
  p_busqueda character varying DEFAULT ''::character varying,
  p_limite integer DEFAULT 10,
  p_offset integer DEFAULT 0,
  p_id_tipo_orden integer DEFAULT NULL::integer,
  p_id_estado_ciclo integer DEFAULT NULL::integer,
  p_id_sucursal integer DEFAULT NULL::integer,
  p_id_almacen integer DEFAULT NULL::integer,
  p_id_cliente integer DEFAULT NULL::integer,
  p_emitido_sunat boolean DEFAULT NULL::boolean,
  p_fecha_desde date DEFAULT NULL::date,
  p_fecha_hasta date DEFAULT NULL::date,
  p_codigo_tipo_orden character varying DEFAULT NULL::character varying,
  p_sin_actividad_vigente boolean DEFAULT NULL::boolean,
  p_id_proveedor integer DEFAULT NULL::integer,
  p_codigo_estado_ciclo character varying DEFAULT NULL::character varying,
  p_avance_recarga character varying DEFAULT NULL::character varying
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_registros JSON;
    v_total BIGINT;
    v_resumen JSON;
    v_estados_ciclo TEXT[];
BEGIN
    SET TIME ZONE 'America/Lima';

    IF NULLIF(TRIM(COALESCE(p_codigo_estado_ciclo, '')), '') IS NOT NULL THEN
        SELECT array_agg(UPPER(TRIM(x))) FILTER (WHERE TRIM(x) <> '')
        INTO v_estados_ciclo
        FROM unnest(string_to_array(p_codigo_estado_ciclo, ',')) AS x;
    END IF;

    SELECT COUNT(*),
           json_build_object(
               'total', COUNT(*),
               'borrador', COUNT(*) FILTER (WHERE ec.nombre = 'BORRADOR'),
               'generada', COUNT(*) FILTER (WHERE ec.nombre = 'GENERADA'),
               'emitida_sunat', COUNT(*) FILTER (WHERE ec.nombre = 'EMITIDA_SUNAT'),
               'anulada', COUNT(*) FILTER (WHERE ec.nombre = 'ANULADA')
           )
    INTO v_total, v_resumen
    FROM doc_salida d
    JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
    JOIN gen_lista_opciones tor ON tor.id = d.id_tipo_orden
    LEFT JOIN cli_clientes cli ON cli.id = d.id_cliente
    WHERE d.estado = 1
      AND (p_id_tipo_orden IS NULL OR d.id_tipo_orden = p_id_tipo_orden)
      AND (COALESCE(p_codigo_tipo_orden,'') = '' OR tor.nombre = UPPER(TRIM(p_codigo_tipo_orden)))
      AND (p_id_estado_ciclo IS NULL OR d.id_estado_ciclo = p_id_estado_ciclo)
      AND (p_id_sucursal IS NULL OR d.id_sucursal = p_id_sucursal)
      AND (p_id_almacen IS NULL OR d.id_almacen = p_id_almacen)
      AND (p_id_cliente IS NULL OR d.id_cliente = p_id_cliente)
      AND (p_id_proveedor IS NULL OR d.id_proveedor = p_id_proveedor)
      AND (v_estados_ciclo IS NULL OR ec.nombre = ANY (v_estados_ciclo))
      -- Avance de la recarga en planta: FALTAN_CILINDROS, FALTA_COMPROBANTE o COMPLETA.
      AND (
          COALESCE(p_avance_recarga, '') = ''
          OR (
              tor.nombre = 'RECARGA_PLANTA_EXTERNA'
              AND ec.nombre NOT IN ('BORRADOR', 'ANULADA')
              AND (
                  SELECT CASE UPPER(TRIM(p_avance_recarga))
                      WHEN 'FALTAN_CILINDROS' THEN BOOL_OR(NOT cr.llego)
                      WHEN 'FALTA_COMPROBANTE' THEN BOOL_OR(cr.id_comprobante_compra IS NULL)
                      WHEN 'COMPLETA' THEN BOOL_AND(cr.llego AND cr.id_comprobante_compra IS NOT NULL)
                  END
                  FROM bal_cilindros_recarga_planta(d.id) cr
              )
          )
      )
      AND (p_emitido_sunat IS NULL OR d.emitido_sunat = p_emitido_sunat)
      AND (p_fecha_desde IS NULL OR d.fecha >= p_fecha_desde)
      AND (p_fecha_hasta IS NULL OR d.fecha <= p_fecha_hasta)
      AND (
          p_sin_actividad_vigente IS NOT TRUE
          OR (
              ec.nombre NOT IN ('BORRADOR', 'ANULADA')
              AND NOT EXISTS (
                  SELECT 1
                  FROM age_actividad a
                  LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
                  WHERE a.id_doc_salida = d.id
                    AND a.estado = 1
                    AND COALESCE(UPPER(TRIM(ea.nombre)), '') NOT IN ('CANCELADA', 'CANCELADO')
              )
          )
      )
      AND (
          COALESCE(p_busqueda, '') = ''
          OR gen_texto_coincide(COALESCE(d.numero, ''), p_busqueda)
          OR gen_texto_coincide(COALESCE(d.serie, '') || '-' || COALESCE(d.numero_sunat, ''), p_busqueda)
          OR gen_texto_coincide(cli_texto_busqueda(cli), p_busqueda)
          OR gen_texto_coincide(COALESCE(d.observaciones, ''), p_busqueda)
      );

    SELECT COALESCE(json_agg(row_to_json(t)), '[]'::JSON) INTO v_registros
    FROM (
        SELECT
            d.id, d.numero,
            d.id_tipo_orden, tor.nombre AS nombre_tipo_orden,
            d.id_estado_ciclo, ec.nombre AS nombre_estado_ciclo,
            d.emitido_sunat,
            d.serie, d.numero_sunat,
            d.id_estado_sunat, es.nombre AS nombre_estado_sunat,
            d.ticket_sunat,
            (SELECT i.estado FROM doc_gre_intento i WHERE i.id_doc_salida = d.id ORDER BY i.id DESC LIMIT 1) AS gre_estado_envio,
            d.id_venta, vc.serie AS serie_venta, vc.numero AS numero_venta,
            d.fecha, d.fecha_traslado, d.fecha_llegada_almacen,
            d.id_sucursal, suc.nombre AS nombre_sucursal,
            d.id_almacen, alm.nombre AS nombre_almacen,
            d.id_almacen_destino, almdest.nombre AS nombre_almacen_destino,
            d.id_almacen_retorno, almret.nombre AS nombre_almacen_retorno,
            EXISTS (
                SELECT 1
                FROM inv_movimiento m
                JOIN doc_salida_detalle ddr ON ddr.id = m.id_documento_detalle
                JOIN gen_lista_opciones tmv ON tmv.id = m.id_tipo_movimiento
                JOIN gen_lista ltmv ON ltmv.id = tmv.id_lista
                WHERE m.estado = 1
                  AND m.naturaleza = 'BALON'
                  AND ltmv.nombre = 'TipoMovInvUnificado'
                  AND tmv.nombre = 'ENTRADA_PLANTA_EXTERNA'
                  AND ddr.id_doc_salida = d.id
                  AND ddr.id_balon IS NOT NULL
                  AND m.id_balon = ddr.id_balon
            ) AS retorno_fisico,
            d.id_cliente,
            COALESCE(NULLIF(TRIM(cli.razon_social), ''),
                     NULLIF(TRIM(CONCAT_WS(' ', cli.nombres, cli.apellido_paterno, cli.apellido_materno)), '')) AS nombre_cliente,
            d.id_proveedor,
            COALESCE(NULLIF(TRIM(prov.razon_social), ''),
                     NULLIF(TRIM(CONCAT_WS(' ', prov.nombres, prov.apellido_paterno, prov.apellido_materno)), '')) AS nombre_proveedor,
            d.id_comprobante_compra,
            d.lote, d.observaciones,
            (d.id_venta IS NOT NULL) AS detalle_desde_venta,
            CASE
                WHEN d.id_venta IS NOT NULL THEN (
                    SELECT COUNT(*) FROM ven_comprobante_detalle vd
                    WHERE vd.id_comprobante = d.id_venta AND (vd.estado = 1 OR vc.estado = 0)
                )
                ELSE (
                    SELECT COUNT(*) FROM doc_salida_detalle dd
                    WHERE dd.id_doc_salida = d.id AND dd.estado = 1
                )
            END AS total_items,
            (
                SELECT COUNT(*) FROM doc_salida_detalle dd
                WHERE dd.id_doc_salida = d.id AND dd.estado = 1 AND dd.id_balon IS NOT NULL
            ) AS total_cilindros,
            CASE WHEN tor.nombre = 'RECARGA_PLANTA_EXTERNA' THEN (
                SELECT COUNT(*) FILTER (WHERE cr.llego) FROM bal_cilindros_recarga_planta(d.id) cr
            ) END AS total_llegados,
            CASE WHEN tor.nombre = 'RECARGA_PLANTA_EXTERNA' THEN (
                SELECT COUNT(cr.id_comprobante_compra) FROM bal_cilindros_recarga_planta(d.id) cr
            ) END AS total_con_comprobante,
            (
                SELECT COUNT(*) FROM doc_salida_detalle dd
                WHERE dd.id_doc_salida = d.id AND dd.estado = 1 AND dd.id_balon IS NULL
            ) AS total_productos,
            d.fecha_creacion
        FROM doc_salida d
        JOIN gen_lista_opciones tor ON tor.id = d.id_tipo_orden
        JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
        LEFT JOIN gen_lista_opciones es ON es.id = d.id_estado_sunat
        LEFT JOIN ven_comprobante vc ON vc.id = d.id_venta
        LEFT JOIN gen_sucursal suc ON suc.id = d.id_sucursal
        LEFT JOIN gen_almacen alm ON alm.id = d.id_almacen
        LEFT JOIN gen_almacen almdest ON almdest.id = d.id_almacen_destino
        LEFT JOIN gen_almacen almret ON almret.id = d.id_almacen_retorno
        LEFT JOIN cli_clientes cli ON cli.id = d.id_cliente
        LEFT JOIN cli_clientes prov ON prov.id = d.id_proveedor
        WHERE d.estado = 1
          AND (p_id_tipo_orden IS NULL OR d.id_tipo_orden = p_id_tipo_orden)
          AND (COALESCE(p_codigo_tipo_orden,'') = '' OR tor.nombre = UPPER(TRIM(p_codigo_tipo_orden)))
          AND (p_id_estado_ciclo IS NULL OR d.id_estado_ciclo = p_id_estado_ciclo)
          AND (p_id_sucursal IS NULL OR d.id_sucursal = p_id_sucursal)
          AND (p_id_almacen IS NULL OR d.id_almacen = p_id_almacen)
          AND (p_id_cliente IS NULL OR d.id_cliente = p_id_cliente)
          AND (p_id_proveedor IS NULL OR d.id_proveedor = p_id_proveedor)
          AND (v_estados_ciclo IS NULL OR ec.nombre = ANY (v_estados_ciclo))
          -- Avance de la recarga en planta: FALTAN_CILINDROS, FALTA_COMPROBANTE o COMPLETA.
          AND (
              COALESCE(p_avance_recarga, '') = ''
              OR (
                  tor.nombre = 'RECARGA_PLANTA_EXTERNA'
                  AND ec.nombre NOT IN ('BORRADOR', 'ANULADA')
                  AND (
                      SELECT CASE UPPER(TRIM(p_avance_recarga))
                          WHEN 'FALTAN_CILINDROS' THEN BOOL_OR(NOT cr.llego)
                          WHEN 'FALTA_COMPROBANTE' THEN BOOL_OR(cr.id_comprobante_compra IS NULL)
                          WHEN 'COMPLETA' THEN BOOL_AND(cr.llego AND cr.id_comprobante_compra IS NOT NULL)
                      END
                      FROM bal_cilindros_recarga_planta(d.id) cr
                  )
              )
          )
          AND (p_emitido_sunat IS NULL OR d.emitido_sunat = p_emitido_sunat)
          AND (p_fecha_desde IS NULL OR d.fecha >= p_fecha_desde)
          AND (p_fecha_hasta IS NULL OR d.fecha <= p_fecha_hasta)
          AND (
              p_sin_actividad_vigente IS NOT TRUE
              OR (
                  ec.nombre NOT IN ('BORRADOR', 'ANULADA')
                  AND NOT EXISTS (
                      SELECT 1
                      FROM age_actividad a
                      LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
                      WHERE a.id_doc_salida = d.id
                        AND a.estado = 1
                        AND COALESCE(UPPER(TRIM(ea.nombre)), '') NOT IN ('CANCELADA', 'CANCELADO')
                  )
              )
          )
          AND (
              COALESCE(p_busqueda, '') = ''
              OR gen_texto_coincide(COALESCE(d.numero, ''), p_busqueda)
              OR gen_texto_coincide(COALESCE(d.serie, '') || '-' || COALESCE(d.numero_sunat, ''), p_busqueda)
              OR gen_texto_coincide(cli_texto_busqueda(cli), p_busqueda)
              OR gen_texto_coincide(COALESCE(d.observaciones, ''), p_busqueda)
          )
        ORDER BY d.fecha DESC, d.id DESC
        LIMIT p_limite OFFSET p_offset
    ) t;

    RETURN json_build_object('registros', v_registros, 'total', v_total, 'resumen', v_resumen);
END;
$function$;

-- Obtiene salida por id
DROP FUNCTION IF EXISTS public.doc_obtener_salida (p_id integer);

CREATE OR REPLACE FUNCTION public.doc_obtener_salida (p_id integer) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_registro JSON;
    v_id_venta INTEGER;
    v_venta_anulada BOOLEAN;
    v_detalle JSON;
    v_ultimo_item_venta INTEGER := 0;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT d.id_venta INTO v_id_venta FROM doc_salida d WHERE d.id = p_id AND d.estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('registro', NULL);
    END IF;

    IF v_id_venta IS NOT NULL THEN
        SELECT (vc.estado = 0) INTO v_venta_anulada FROM ven_comprobante vc WHERE vc.id = v_id_venta;

        SELECT COALESCE(MAX(vd.item), 0) INTO v_ultimo_item_venta
        FROM ven_comprobante_detalle vd
        WHERE vd.id_comprobante = v_id_venta
          AND (vd.estado = 1 OR v_venta_anulada)
          AND COALESCE(vd.descripcion, '') !~* 'garant[ií]a';

        SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.item), '[]'::JSON) INTO v_detalle
        FROM (
            SELECT
                vd.id,
                vd.item,
                vd.id_producto,
                p.codigo AS codigo_producto,
                COALESCE(vd.descripcion, p.nombre) AS descripcion,
                vd.id_balon,
                b.codigo_balon,
                b.id_tipo_balon,
                tb.nombre AS nombre_tipo_balon,
                alm.nombre AS nombre_almacen_balon,
                tb.capacidad AS capacidad_balon,
                umtb.nombre AS unidad_capacidad_balon,
                tb.id_unidad_medida AS id_unidad_capacidad_balon,
                b.id_producto_gas AS id_producto_gas_balon,
                pgb.nombre AS nombre_producto_gas_balon,
                pgb.codigo AS codigo_producto_gas_balon,
                b.numero_serie AS numero_serie_balon,
                b.id_lote_protocolo_vigente,
                vd.cantidad,
                vd.id_unidad_medida,
                um.nombre AS nombre_unidad_medida,
                um.descripcion AS codigo_unidad_medida,
                COALESCE(pgb.nombre, p.nombre) AS nombre_producto,
                NULL::VARCHAR AS glosa,
                NULL::INTEGER AS id_movimiento,
                'VENTA'::VARCHAR AS origen_detalle
            FROM ven_comprobante_detalle vd
            LEFT JOIN pro_producto p ON p.id = vd.id_producto
            LEFT JOIN bal_balon b ON b.id = vd.id_balon
            LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
            LEFT JOIN gen_lista_opciones umtb ON umtb.id = tb.id_unidad_medida
            LEFT JOIN pro_producto pgb ON pgb.id = b.id_producto_gas
            LEFT JOIN gen_almacen alm ON alm.id = b.id_almacen
            LEFT JOIN gen_lista_opciones um ON um.id = vd.id_unidad_medida
            WHERE vd.id_comprobante = v_id_venta
              AND (vd.estado = 1 OR v_venta_anulada)
              AND COALESCE(vd.descripcion, '') !~* 'garant[ií]a'
            UNION ALL
            SELECT
                pd.id,
                v_ultimo_item_venta + (ROW_NUMBER() OVER (ORDER BY pd.id))::INTEGER AS item,
                NULL::INTEGER AS id_producto,
                b.codigo_balon AS codigo_producto,
                (
                    'Cilindro en préstamo — '
                    || COALESCE(b.codigo_balon, 'sin código')
                    || COALESCE(' (' || tb.nombre || ')', '')
                )::VARCHAR AS descripcion,
                pd.id_balon,
                b.codigo_balon,
                b.id_tipo_balon,
                tb.nombre AS nombre_tipo_balon,
                alm.nombre AS nombre_almacen_balon,
                tb.capacidad AS capacidad_balon,
                umtb.nombre AS unidad_capacidad_balon,
                tb.id_unidad_medida AS id_unidad_capacidad_balon,
                b.id_producto_gas AS id_producto_gas_balon,
                pgb.nombre AS nombre_producto_gas_balon,
                pgb.codigo AS codigo_producto_gas_balon,
                b.numero_serie AS numero_serie_balon,
                b.id_lote_protocolo_vigente,
                1::NUMERIC AS cantidad,
                NULL::INTEGER AS id_unidad_medida,
                NULL::VARCHAR AS nombre_unidad_medida,
                NULL::VARCHAR AS codigo_unidad_medida,
                COALESCE(pgb.nombre, tb.nombre)::VARCHAR AS nombre_producto,
                NULL::VARCHAR AS glosa,
                NULL::INTEGER AS id_movimiento,
                'PRESTAMO'::VARCHAR AS origen_detalle
            FROM bal_prestamo pr
            INNER JOIN bal_prestamo_detalle pd
                ON pd.id_prestamo = pr.id AND pd.estado = 1
            LEFT JOIN bal_balon b ON b.id = pd.id_balon
            LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
            LEFT JOIN gen_lista_opciones umtb ON umtb.id = tb.id_unidad_medida
            LEFT JOIN pro_producto pgb ON pgb.id = b.id_producto_gas
            LEFT JOIN gen_almacen alm ON alm.id = b.id_almacen
            WHERE pr.id_comprobante_venta = v_id_venta
              AND pr.estado = 1
              AND pd.rol = 'ENTREGADO'
              AND pd.id_balon IS NOT NULL
              AND NOT EXISTS (
                  SELECT 1
                  FROM ven_comprobante_detalle vd_bal
                  WHERE vd_bal.id_comprobante = v_id_venta
                    AND vd_bal.id_balon = pd.id_balon
                    AND (vd_bal.estado = 1 OR v_venta_anulada)
                    AND COALESCE(vd_bal.descripcion, '') !~* 'garant[ií]a'
              )
        ) t;
    ELSE
        SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.item), '[]'::JSON) INTO v_detalle
        FROM (
            SELECT
                dd.id,
                dd.item,
                dd.id_producto,
                p.codigo AS codigo_producto,
                COALESCE(dd.descripcion, p.nombre, b.codigo_balon) AS descripcion,
                dd.id_balon,
                b.codigo_balon,
                b.id_tipo_balon,
                tb.nombre AS nombre_tipo_balon,
                alm.nombre AS nombre_almacen_balon,
                tb.capacidad AS capacidad_balon,
                umtb.nombre AS unidad_capacidad_balon,
                tb.id_unidad_medida AS id_unidad_capacidad_balon,
                b.id_producto_gas AS id_producto_gas_balon,
                pgb.nombre AS nombre_producto_gas_balon,
                pgb.codigo AS codigo_producto_gas_balon,
                b.numero_serie AS numero_serie_balon,
                b.id_lote_protocolo_vigente,
                dd.cantidad,
                dd.id_unidad_medida,
                um.nombre AS nombre_unidad_medida,
                um.descripcion AS codigo_unidad_medida,
                p.nombre AS nombre_producto,
                dd.glosa,
                dd.id_movimiento,
                'PROPIO'::VARCHAR AS origen_detalle,
                cr.llego,
                cr.fecha_llegada,
                cr.id_almacen_llegada,
                allg.nombre AS nombre_almacen_llegada,
                dd.serie_guia_ingreso,
                dd.numero_guia_ingreso,
                -- Gas anotado al llegar sin comprobante, en la unidad de la capacidad del cilindro.
                dd.cantidad_gas_llegada,
                cr.id_comprobante_compra,
                COALESCE(NULLIF(TRIM(CONCAT_WS('-', ccr.serie, ccr.numero)), ''), '#' || ccr.id) AS comprobante_compra
            FROM doc_salida_detalle dd
            -- Solo tiene filas en una recarga en planta externa.
            LEFT JOIN (
                SELECT c.*
                FROM doc_salida ds
                JOIN gen_lista_opciones t ON t.id = ds.id_tipo_orden AND t.nombre = 'RECARGA_PLANTA_EXTERNA'
                CROSS JOIN LATERAL bal_cilindros_recarga_planta(ds.id) c
                WHERE ds.id = p_id
            ) cr ON cr.id_detalle = dd.id
            LEFT JOIN gen_almacen allg ON allg.id = cr.id_almacen_llegada
            LEFT JOIN com_comprobante_compra ccr ON ccr.id = cr.id_comprobante_compra
            LEFT JOIN pro_producto p ON p.id = dd.id_producto
            LEFT JOIN bal_balon b ON b.id = dd.id_balon
            LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
            LEFT JOIN gen_lista_opciones umtb ON umtb.id = tb.id_unidad_medida
            LEFT JOIN pro_producto pgb ON pgb.id = b.id_producto_gas
            LEFT JOIN gen_almacen alm ON alm.id = b.id_almacen
            LEFT JOIN gen_lista_opciones um ON um.id = dd.id_unidad_medida
            WHERE dd.id_doc_salida = p_id AND dd.estado = 1
        ) t;
    END IF;

    SELECT row_to_json(t) INTO v_registro
    FROM (
        SELECT
            d.id, d.numero, d.id_empresa,
            (SELECT a.id FROM age_actividad a
             JOIN gen_lista_opciones ta ON ta.id = a.id_tipo_actividad
             LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
             WHERE a.id_doc_salida = d.id AND a.estado = 1 AND UPPER(TRIM(ta.nombre)) = 'REPARTO'
               AND COALESCE(UPPER(TRIM(ea.nombre)), '') NOT IN ('CANCELADA', 'CANCELADO')
             ORDER BY a.id DESC LIMIT 1) AS id_actividad_reparto,
            (SELECT r.id FROM age_reparto_activo_orden(d.id) r) AS id_reparto_activo,
            (SELECT r.nombre_estado FROM age_reparto_activo_orden(d.id) r) AS estado_reparto_activo,
            d.id_tipo_orden, tor.nombre AS nombre_tipo_orden,
            d.id_estado_ciclo, ec.nombre AS nombre_estado_ciclo,
            d.emitido_sunat,
            d.id_venta, vc.serie AS serie_venta, vc.numero AS numero_venta,
            d.id_doc_salida_origen,
            d.id_sucursal, suc.nombre AS nombre_sucursal,
            d.id_almacen, alm.nombre AS nombre_almacen,
            d.id_almacen_destino,
            almdest.nombre AS nombre_almacen_destino,
            almdest.ubicacion AS direccion_almacen_destino,
            almdest.id_distrito AS id_distrito_almacen_destino,
            almdest.id_provincia AS id_provincia_almacen_destino,
            almdest.id_departamento AS id_departamento_almacen_destino,
            depalmdest.id_pais AS id_pais_almacen_destino,
            alm.ubicacion AS direccion_almacen,
            alm.id_distrito AS id_distrito_almacen,
            alm.id_provincia AS id_provincia_almacen,
            alm.id_departamento AS id_departamento_almacen,
            distalm.codigo_ubigeo AS ubigeo_almacen,
            depalm.id_pais AS id_pais_almacen,
            d.id_cliente,
            COALESCE(NULLIF(TRIM(cli.razon_social), ''),
                     NULLIF(TRIM(CONCAT_WS(' ', cli.nombres, cli.apellido_paterno, cli.apellido_materno)), '')) AS nombre_cliente,
            d.id_destinatario, d.destinatario_nombre, d.destinatario_documento,
            COALESCE(NULLIF(TRIM(d.destinatario_nombre), ''),
                     NULLIF(TRIM(dest.razon_social), ''),
                     NULLIF(TRIM(CONCAT_WS(' ', dest.nombres, dest.apellido_paterno, dest.apellido_materno)), '')) AS nombre_destinatario,
            COALESCE(NULLIF(TRIM(d.destinatario_documento), ''), dest.numero_documento) AS documento_destinatario,
            tddest.nombre AS nombre_tipo_doc_destinatario,
            COALESCE(NULLIF(TRIM(d.remitente_documento), ''), cli.numero_documento) AS documento_cliente,
            tdcli.nombre AS nombre_tipo_doc_cliente,
            d.id_proveedor,
            COALESCE(NULLIF(TRIM(prov.razon_social), ''),
                     NULLIF(TRIM(CONCAT_WS(' ', prov.nombres, prov.apellido_paterno, prov.apellido_materno)), '')) AS nombre_proveedor,
            prov.numero_documento AS documento_proveedor,
            d.fecha, d.fecha_emision_gre,
            (SELECT i.estado FROM doc_gre_intento i WHERE i.id_doc_salida = d.id ORDER BY i.id DESC LIMIT 1) AS gre_estado_envio,
            (SELECT i.entorno FROM doc_gre_intento i WHERE i.id_doc_salida = d.id ORDER BY i.id DESC LIMIT 1) AS gre_entorno,
            d.fecha_traslado, d.fecha_retorno,
            d.id_tipo_guia_remision, tgr.nombre AS nombre_tipo_guia_remision,
            tgr.descripcion AS codigo_tipo_guia,
            d.serie, d.numero_sunat,
            d.id_estado_sunat, es.nombre AS nombre_estado_sunat,
            d.ticket_sunat, d.hash_documento, d.cdr_respuesta,
            d.tipo_cambio,
            d.id_motivo_traslado, mt.nombre AS nombre_motivo_traslado,
            mt.descripcion AS codigo_motivo_traslado,
            d.id_modalidad_traslado, mod.nombre AS nombre_modalidad_traslado,
            mod.descripcion AS codigo_modalidad_traslado,
            d.id_unidad_medida, umd.nombre AS nombre_unidad_medida,
            umd.descripcion AS codigo_unidad_medida,
            d.peso_bruto, d.numero_bultos,
            d.direccion_origen, d.id_distrito_origen,
            disto.codigo_ubigeo AS ubigeo_origen,
            disto.id_provincia AS id_provincia_origen,
            provo.id_departamento AS id_departamento_origen,
            depo.id_pais AS id_pais_origen,
            d.direccion_llegada, d.id_distrito_llegada,
            distl.codigo_ubigeo AS ubigeo_llegada,
            distl.id_provincia AS id_provincia_llegada,
            provl.id_departamento AS id_departamento_llegada,
            depl.id_pais AS id_pais_llegada,
            d.direccion_entrega, d.referencia_entrega, d.latitud, d.longitud,
            d.id_distrito_entrega, distent.nombre AS nombre_distrito_entrega,
            distent.codigo_ubigeo AS ubigeo_entrega,
            distent.id_provincia AS id_provincia_entrega,
            propent.id_departamento AS id_departamento_entrega,
            depent.id_pais AS id_pais_entrega,
            d.id_direccion_cliente,
            d.id_transportista,
            COALESCE(NULLIF(TRIM(trans.razon_social), ''),
                     NULLIF(TRIM(CONCAT_WS(' ', trans.nombres, trans.apellido_paterno, trans.apellido_materno)), '')) AS nombre_transportista,
            trans.numero_documento AS documento_transportista,
            d.id_chofer,
            TRIM(CONCAT_WS(
                ' ',
                COALESCE(NULLIF(TRIM(tra.nombres), ''), cho.nombres),
                COALESCE(NULLIF(TRIM(tra.apellido_paterno), ''), cho.apellido_paterno),
                COALESCE(NULLIF(TRIM(tra.apellido_materno), ''), cho.apellido_materno)
            )) AS nombre_chofer,
            COALESCE(NULLIF(TRIM(tra.nombres), ''), NULLIF(TRIM(cho.nombres), '')) AS nombres_chofer,
            COALESCE(NULLIF(TRIM(tra.apellido_paterno), ''), NULLIF(TRIM(cho.apellido_paterno), '')) AS apellido_paterno_chofer,
            COALESCE(NULLIF(TRIM(tra.apellido_materno), ''), NULLIF(TRIM(cho.apellido_materno), '')) AS apellido_materno_chofer,
            COALESCE(NULLIF(TRIM(tra.numero_documento), ''), cho.numero_documento) AS documento_chofer,
            COALESCE(tdtra.descripcion, tdch.descripcion) AS codigo_tipo_doc_chofer,
            (SELECT lic.codigo FROM gen_licencia lic
              WHERE lic.id_chofer = cho.id AND lic.estado = 1
              ORDER BY lic.fecha_vencimiento DESC, lic.fecha_emision DESC, lic.id DESC LIMIT 1) AS licencia_chofer,
            (SELECT lic.fecha_vencimiento FROM gen_licencia lic
              WHERE lic.id_chofer = cho.id AND lic.estado = 1
              ORDER BY lic.fecha_vencimiento DESC, lic.fecha_emision DESC, lic.id DESC LIMIT 1) AS licencia_chofer_vencimiento,
            d.id_vehiculo, veh.placa AS placa_vehiculo, veh.placa,
            d.id_responsable, d.remitente_nombre, d.remitente_documento,
            d.id_comprobante_compra,
            d.serie_guia_salida, d.numero_guia_salida,
            d.serie_guia_ingreso, d.numero_guia_ingreso,
            d.serie_factura, d.numero_factura,
            d.fecha_llegada_almacen, d.lote, d.fecha_vencimiento_lote, d.fecha_prueba_hidrostatica,
            d.id_lote_protocolo,
            d.id_almacen_retorno, almret.nombre AS nombre_almacen_retorno,
            EXISTS (
                SELECT 1
                FROM inv_movimiento m
                JOIN doc_salida_detalle ddr ON ddr.id = m.id_documento_detalle
                JOIN gen_lista_opciones tmv ON tmv.id = m.id_tipo_movimiento
                JOIN gen_lista ltmv ON ltmv.id = tmv.id_lista
                WHERE m.estado = 1
                  AND m.naturaleza = 'BALON'
                  AND ltmv.nombre = 'TipoMovInvUnificado'
                  AND tmv.nombre = 'ENTRADA_PLANTA_EXTERNA'
                  AND ddr.id_doc_salida = d.id
                  AND ddr.id_balon IS NOT NULL
                  AND m.id_balon = ddr.id_balon
            ) AS retorno_fisico,
            d.periodo_contable, d.operacion, d.observaciones, d.glosa, d.id_archivo_pdf,
            d.estado, d.fecha_creacion, d.fecha_modificacion,
            d.id_usuario_creacion, uc.nombre AS nombre_usuario_creacion,
            (d.id_venta IS NOT NULL) AS detalle_desde_venta,
            COALESCE(v_venta_anulada, FALSE) AS venta_anulada,
            v_detalle AS detalle,
            av.total_cilindros,
            av.total_llegados,
            av.total_con_comprobante,
            (
                SELECT COALESCE(json_agg(row_to_json(cx) ORDER BY cx.id), '[]'::JSON)
                FROM (
                    SELECT c.id, c.serie, c.numero, c.fecha, c.total_importe,
                           COUNT(dd.id) AS total_cilindros
                    FROM com_comprobante_compra c
                    LEFT JOIN doc_salida_detalle dd
                        ON dd.id_comprobante_compra = c.id AND dd.id_doc_salida = d.id AND dd.estado = 1
                    WHERE c.id_doc_salida = d.id AND c.estado = 1
                    GROUP BY c.id
                ) cx
            ) AS compras,
            (
                SELECT COALESCE(json_agg(row_to_json(r)), '[]'::JSON)
                FROM (
                    SELECT dr.id, dr.id_tipo_comprobante, tc.nombre AS nombre_tipo_comprobante,
                           tc.descripcion AS codigo_tipo_comprobante,
                           dr.id_comprobante, dr.serie, dr.numero, dr.fecha
                    FROM doc_salida_referencia dr
                    LEFT JOIN gen_lista_opciones tc ON tc.id = dr.id_tipo_comprobante
                    WHERE dr.id_doc_salida = d.id AND dr.estado = 1
                ) r
            ) AS referencias
        FROM doc_salida d
        LEFT JOIN gen_lista_opciones tor ON tor.id = d.id_tipo_orden
        LEFT JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
        LEFT JOIN gen_lista_opciones es ON es.id = d.id_estado_sunat
        LEFT JOIN gen_lista_opciones tgr ON tgr.id = d.id_tipo_guia_remision
        LEFT JOIN gen_lista_opciones mt ON mt.id = d.id_motivo_traslado
        LEFT JOIN gen_lista_opciones mod ON mod.id = d.id_modalidad_traslado
        LEFT JOIN ven_comprobante vc ON vc.id = d.id_venta
        LEFT JOIN gen_sucursal suc ON suc.id = d.id_sucursal
        LEFT JOIN gen_almacen alm ON alm.id = d.id_almacen
        LEFT JOIN gen_almacen almdest ON almdest.id = d.id_almacen_destino
        LEFT JOIN gen_almacen almret ON almret.id = d.id_almacen_retorno
        LEFT JOIN cli_clientes cli ON cli.id = d.id_cliente
        LEFT JOIN cli_clientes prov ON prov.id = d.id_proveedor
        LEFT JOIN gen_vehiculo veh ON veh.id = d.id_vehiculo
        LEFT JOIN gen_lista_opciones umd ON umd.id = d.id_unidad_medida
        LEFT JOIN gen_distrito distalm ON distalm.id = alm.id_distrito
        LEFT JOIN gen_departamento depalm ON depalm.id = alm.id_departamento
        LEFT JOIN gen_departamento depalmdest ON depalmdest.id = almdest.id_departamento
        LEFT JOIN gen_distrito disto ON disto.id = d.id_distrito_origen
        LEFT JOIN gen_provincia provo ON provo.id = disto.id_provincia
        LEFT JOIN gen_departamento depo ON depo.id = provo.id_departamento
        LEFT JOIN gen_distrito distl ON distl.id = d.id_distrito_llegada
        LEFT JOIN gen_provincia provl ON provl.id = distl.id_provincia
        LEFT JOIN gen_departamento depl ON depl.id = provl.id_departamento
        LEFT JOIN gen_distrito distent ON distent.id = d.id_distrito_entrega
        LEFT JOIN gen_provincia propent ON propent.id = distent.id_provincia
        LEFT JOIN gen_departamento depent ON depent.id = propent.id_departamento
        LEFT JOIN cli_clientes trans ON trans.id = d.id_transportista
        LEFT JOIN cli_clientes dest ON dest.id = d.id_destinatario
        LEFT JOIN gen_chofer cho ON cho.id = d.id_chofer
        LEFT JOIN tra_trabajadores tra ON tra.id = cho.id_trabajador AND tra.estado = 1
        LEFT JOIN gen_lista_opciones tdch ON tdch.id = cho.id_tipo_documento
        LEFT JOIN gen_lista_opciones tdtra ON tdtra.id = tra.id_tipo_documento
        LEFT JOIN gen_lista_opciones tddest ON tddest.id = dest.id_tipo_documento
        LEFT JOIN gen_lista_opciones tdcli ON tdcli.id = cli.id_tipo_documento
        LEFT JOIN auth_usuarios uc ON uc.id = d.id_usuario_creacion
        LEFT JOIN LATERAL (
            SELECT COUNT(*) AS total_cilindros,
                   COUNT(*) FILTER (WHERE cr.llego) AS total_llegados,
                   COUNT(cr.id_comprobante_compra) AS total_con_comprobante
            FROM bal_cilindros_recarga_planta(d.id) cr
        ) av ON tor.nombre = 'RECARGA_PLANTA_EXTERNA'
        WHERE d.id = p_id AND d.estado = 1
    ) t;

    RETURN json_build_object('registro', v_registro);
END;
$function$;

-- Anula un documento de salida y libera la custodia de sus cilindros
DROP FUNCTION IF EXISTS public.doc_anular_salida (
  p_id integer,
  p_motivo character varying,
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.doc_anular_salida (
  p_id integer,
  p_motivo character varying DEFAULT NULL::character varying,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_doc RECORD;
    v_compras TEXT;
    v_id_anulada INTEGER;
    v_rev JSON;
    v_id_disponible INTEGER;
    v_id_pend_envio INTEGER;
    v_id_transito INTEGER;
    v_balon RECORD;
    v_mov JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT d.*, ec.nombre AS estado_ciclo
    INTO v_doc
    FROM doc_salida d
    JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
    WHERE d.id = p_id AND d.estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('error', 'El documento de salida no existe o ya fue eliminado', 'registro', NULL);
    END IF;

    IF v_doc.estado_ciclo = 'ANULADA' THEN
        RETURN doc_obtener_salida(p_id);
    END IF;

    IF COALESCE(v_doc.emitido_sunat, FALSE) THEN
        RETURN json_build_object(
            'error',
            'El documento fue aceptado por SUNAT; requiere comunicación de baja, no anulación directa',
            'registro', NULL
        );
    END IF;

    IF NULLIF(TRIM(COALESCE(v_doc.ticket_sunat, '')), '') IS NOT NULL THEN
        RETURN json_build_object(
            'error',
            'La guía tiene un ticket SUNAT pendiente; consulta el CDR o espera la aceptación antes de anular',
            'registro', NULL
        );
    END IF;

    SELECT string_agg(COALESCE(NULLIF(TRIM(CONCAT_WS('-', c.serie, c.numero)), ''), '#' || c.id), ', ' ORDER BY c.id)
    INTO v_compras
    FROM com_comprobante_compra c
    WHERE c.estado = 1
      AND (c.id = v_doc.id_comprobante_compra OR c.id_doc_salida = p_id);

    IF v_compras IS NOT NULL THEN
        RETURN json_build_object(
            'error', format(
                CASE WHEN POSITION(',' IN v_compras) > 0
                     THEN 'La orden tiene las compras %s vinculadas; anúlalas primero en Compras'
                     ELSE 'La orden tiene la compra %s vinculada; anúlala primero en Compras' END,
                v_compras
            ),
            'registro', NULL
        );
    END IF;

    IF EXISTS (
        SELECT 1
        FROM age_actividad a
        JOIN gen_lista_opciones ta ON ta.id = a.id_tipo_actividad
        LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
        WHERE a.id_doc_salida = p_id
          AND a.estado = 1
          AND UPPER(TRIM(ta.nombre)) = 'REPARTO'
          AND UPPER(TRIM(COALESCE(ea.nombre, ''))) = 'REALIZADA'
    ) THEN
        RETURN json_build_object(
            'error',
            'El reparto de esta orden ya fue entregado al cliente; no se puede anular. '
            || 'Registra la devolución de los cilindros o emite una nota de crédito.',
            'registro', NULL
        );
    END IF;

    IF EXISTS (
        SELECT 1
        FROM age_actividad a
        LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
        WHERE a.id_doc_salida = p_id
          AND a.estado = 1
          AND COALESCE(UPPER(TRIM(ea.nombre)), '') NOT IN (
              'CANCELADA', 'CANCELADO', 'REALIZADA'
          )
    ) THEN
        RETURN json_build_object(
            'error', 'Hay actividad de reparto vigente; cancélala antes de anular la OS',
            'registro', NULL
        );
    END IF;

    SELECT lo.id INTO v_id_disponible
    FROM gen_lista_opciones lo
    JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'DISPONIBLE' AND lo.estado = 1
    LIMIT 1;

    SELECT lo.id INTO v_id_pend_envio
    FROM gen_lista_opciones lo
    JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'PENDIENTE_ENVIO' AND lo.estado = 1
    LIMIT 1;

    SELECT lo.id INTO v_id_transito
    FROM gen_lista_opciones lo
    JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'EN_TRANSITO' AND lo.estado = 1
    LIMIT 1;

    IF v_id_disponible IS NULL OR v_id_pend_envio IS NULL OR v_id_transito IS NULL THEN
        RETURN json_build_object(
            'error', 'Faltan estados DISPONIBLE, PENDIENTE_ENVIO o EN_TRANSITO en catalogo EstadoBalon',
            'registro', NULL
        );
    END IF;

    SELECT lo.id INTO v_id_anulada
    FROM gen_lista_opciones lo
    JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoCicloSalida' AND lo.nombre = 'ANULADA' AND lo.estado = 1;

    IF v_id_anulada IS NULL THEN
        RETURN json_build_object(
            'error', 'No se encontro el estado ANULADA en catalogo EstadoCicloSalida',
            'registro', NULL
        );
    END IF;

    IF v_doc.id_venta IS NULL THEN
        v_rev := inv_revertir_por_documento('ORDEN_SALIDA', p_id, p_id_usuario_auditoria);

        IF v_rev->>'error' IS NOT NULL THEN
            RAISE EXCEPTION '%', v_rev->>'error';
        END IF;

        UPDATE doc_salida_detalle
        SET id_movimiento = NULL,
            id_comprobante_compra = NULL,
            fecha_llegada = NULL,
            id_almacen_llegada = NULL,
            serie_guia_ingreso = NULL,
            numero_guia_ingreso = NULL,
            cantidad_gas_llegada = NULL,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_doc_salida = p_id;
    END IF;

    -- Los cilindros de la orden que siguen pendientes de envío / en tránsito
    -- vuelven al almacén. Si su último movimiento vigente es una salida (p. ej.
    -- "Salida préstamo" registrada con la venta), el retorno se registra como
    -- ENTRADA_DEVOLUCION para que el historial del cilindro lo muestre; antes
    -- se cambiaba el estado con un UPDATE directo y el historial quedaba en la
    -- salida, con el cliente aún como ubicación.
    FOR v_balon IN
        SELECT b.id,
               COALESCE(v_doc.id_almacen, b.id_almacen) AS id_almacen_destino,
               ult.id_cliente,
               COALESCE(inv_signo_tipo_movimiento(ult.id_tipo_movimiento), 0) < 0 AS ultimo_es_salida
        FROM bal_balon b
        LEFT JOIN LATERAL (
            SELECT m.id_tipo_movimiento, m.id_cliente
            FROM inv_movimiento m
            WHERE m.estado = 1 AND m.naturaleza = 'BALON' AND m.id_balon = b.id
            ORDER BY m.fecha DESC, m.id DESC
            LIMIT 1
        ) ult ON TRUE
        WHERE b.estado = 1
          AND b.id_estado_balon IN (v_id_pend_envio, v_id_transito)
          AND b.id IN (
              SELECT dd.id_balon
              FROM doc_salida_detalle dd
              WHERE dd.id_doc_salida = p_id
                AND dd.id_balon IS NOT NULL
                AND dd.estado = 1
              UNION
              SELECT vd.id_balon
              FROM ven_comprobante_detalle vd
              WHERE v_doc.id_venta IS NOT NULL
                AND vd.id_comprobante = v_doc.id_venta
                AND vd.id_balon IS NOT NULL
                AND COALESCE(vd.descripcion, '') !~* 'garant[ií]a'
              UNION
              SELECT pd.id_balon
              FROM bal_prestamo pr
              INNER JOIN bal_prestamo_detalle pd
                  ON pd.id_prestamo = pr.id AND pd.estado = 1
              WHERE v_doc.id_venta IS NOT NULL
                AND pr.id_comprobante_venta = v_doc.id_venta
                AND pr.estado = 1
                AND pd.rol = 'ENTREGADO'
                AND pd.id_balon IS NOT NULL
          )
    LOOP
        IF v_balon.ultimo_es_salida AND v_balon.id_almacen_destino IS NOT NULL THEN
            v_mov := inv_registrar_movimiento(
                p_naturaleza                   => 'BALON',
                p_codigo_tipo_movimiento       => 'ENTRADA_DEVOLUCION',
                p_fecha                        => LOCALTIMESTAMP,
                p_id_balon                     => v_balon.id,
                p_cantidad                     => 1,
                p_id_almacen_destino           => v_balon.id_almacen_destino,
                p_id_cliente                   => v_balon.id_cliente,
                p_codigo_tipo_documento_origen => 'ORDEN_SALIDA',
                p_id_documento_origen          => p_id,
                p_glosa                        => LEFT(format(
                    'Retorno a almacén por anulación de orden %s: %s',
                    COALESCE(v_doc.numero, '#' || p_id),
                    COALESCE(NULLIF(TRIM(p_motivo), ''), 'sin motivo indicado')
                ), 300),
                p_id_usuario_auditoria         => p_id_usuario_auditoria,
                p_forzar                       => TRUE
            );
            IF v_mov->>'error' IS NOT NULL THEN
                RAISE EXCEPTION '%', v_mov->>'error';
            END IF;
        ELSE
            UPDATE bal_balon
            SET id_estado_balon = v_id_disponible,
                id_almacen = v_balon.id_almacen_destino,
                id_cliente_ubicacion = NULL,
                id_usuario_modificacion = p_id_usuario_auditoria,
                fecha_modificacion = NOW()
            WHERE id = v_balon.id;
        END IF;
    END LOOP;


    UPDATE doc_salida
    SET id_estado_ciclo = v_id_anulada,
        observaciones = TRIM(BOTH ' ' FROM CONCAT_WS(' | ',
            NULLIF(observaciones, ''),
            'Anulada: ' || COALESCE(NULLIF(TRIM(p_motivo), ''), 'sin motivo indicado'))),
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id;

    RETURN doc_obtener_salida(p_id);
END;
$function$;

-- Reparto de una guía de recarga: se inicia y culmina sin exigir ni mover el estado de los cilindros.
-- Se ajusta la función que tenga la base para no traer otros cambios suyos.
DO $m$
DECLARE
  v_fn text;
  v_def text;
  v_nueva text;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY['age_iniciar_entrega', 'age_culminar_entrega'] LOOP
    SELECT REPLACE(pg_get_functiondef(p.oid), E'\r', '') INTO STRICT v_def
    FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = v_fn;
    CONTINUE WHEN POSITION('RECARGA_PLANTA_EXTERNA' IN v_def) > 0;

    v_nueva := REPLACE(v_def, $a$    WHERE ai.id_actividad = p_id AND ai.estado = 1;

    IF v_cilindros_tot > 0$a$, $b$    WHERE ai.id_actividad = p_id AND ai.estado = 1
      -- Recarga en planta: la guía ya dejó los cilindros EN_RECARGA_EXTERNA; el reparto no los mueve.
      AND v_act.tipo_orden IS DISTINCT FROM 'RECARGA_PLANTA_EXTERNA';

    IF v_cilindros_tot > 0$b$);
    IF v_nueva = v_def THEN RAISE EXCEPTION '%: no se encontró el conteo de cilindros', v_fn; END IF;
    v_def := v_nueva;
    v_nueva := REPLACE(v_def, $a$      AND ai.id_balon = b.id
$a$, $b$      AND ai.id_balon = b.id
      AND v_act.tipo_orden IS DISTINCT FROM 'RECARGA_PLANTA_EXTERNA'
$b$);
    IF v_nueva = v_def THEN RAISE EXCEPTION '%: no se encontró la actualización de cilindros', v_fn; END IF;
    EXECUTE v_nueva;
  END LOOP;
END
$m$;

-- Guías anteriores: la compra vinculada cubría la guía completa y el ingreso era de todos los cilindros.
UPDATE com_comprobante_compra c
SET id_doc_salida = d.id
FROM doc_salida d
JOIN gen_lista_opciones tor ON tor.id = d.id_tipo_orden AND tor.nombre = 'RECARGA_PLANTA_EXTERNA'
WHERE d.id_comprobante_compra = c.id AND d.estado = 1 AND c.estado = 1 AND c.id_doc_salida IS NULL;

UPDATE doc_salida_detalle dd
SET id_comprobante_compra = x.id_compra
FROM (
  SELECT d.id, COALESCE(cab.id, (
    SELECT MAX(c.id) FROM com_comprobante_compra c WHERE c.id_doc_salida = d.id AND c.estado = 1
  )) AS id_compra
  FROM doc_salida d
  JOIN gen_lista_opciones tor ON tor.id = d.id_tipo_orden AND tor.nombre = 'RECARGA_PLANTA_EXTERNA'
  LEFT JOIN com_comprobante_compra cab ON cab.id = d.id_comprobante_compra AND cab.estado = 1
  WHERE d.estado = 1
) x
WHERE dd.id_doc_salida = x.id
  AND dd.estado = 1
  AND dd.id_balon IS NOT NULL
  AND dd.id_comprobante_compra IS NULL
  AND x.id_compra IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM doc_salida_detalle o WHERE o.id_doc_salida = x.id AND o.id_comprobante_compra IS NOT NULL
  );

UPDATE doc_salida_detalle dd
SET fecha_llegada = d.fecha_llegada_almacen,
    id_almacen_llegada = COALESCE(d.id_almacen_retorno, d.id_almacen),
    serie_guia_ingreso = d.serie_guia_ingreso,
    numero_guia_ingreso = d.numero_guia_ingreso
FROM doc_salida d
JOIN gen_lista_opciones tor ON tor.id = d.id_tipo_orden AND tor.nombre = 'RECARGA_PLANTA_EXTERNA'
CROSS JOIN LATERAL bal_cilindros_recarga_planta(d.id) cr
WHERE d.estado = 1
  AND dd.id = cr.id_detalle
  AND cr.llego
  AND dd.fecha_llegada IS NULL
  AND dd.id_almacen_llegada IS NULL;

COMMIT;
