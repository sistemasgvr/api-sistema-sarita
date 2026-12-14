-- Módulo de devoluciones / reembolsos (interno, sin SUNAT).
--  * Tablas ven_devolucion y ven_devolucion_detalle + catálogos y permisos.
--  * Funciones de saldo devolvible, crear, anular, listar, obtener y dashboard.
--  * dash_ventas_netas resta las devoluciones vigentes del rango.
--  * ven_obtener_comprobante y ven_crear_comprobante (NC) descuentan lo ya devuelto.
-- Generado desde los archivos de tablas/, seeds/ y funciones/ (no editar a mano: regenerar).
-- Reversión: docs/reversion-20261211-devoluciones-produccion.sql
BEGIN;

SET LOCAL lock_timeout = '5s';


-- ==== tablas/ventas/ven_devolucion.sql ====
-- Devoluciones / reembolsos internos (sin SUNAT) de un comprobante de venta
CREATE SEQUENCE IF NOT EXISTS public.ven_devolucion_codigo_seq AS integer START
WITH
  1 INCREMENT BY 1 NO MINVALUE NO MAXVALUE CACHE 1;

CREATE TABLE IF NOT EXISTS public.ven_devolucion (
  id serial PRIMARY KEY,
  codigo character varying(20) NOT NULL,
  id_comprobante integer NOT NULL REFERENCES public.ven_comprobante (id),
  id_cliente integer NOT NULL,
  id_sucursal integer,
  id_almacen integer REFERENCES public.gen_almacen (id),
  fecha date NOT NULL,
  monto numeric(12, 2) DEFAULT 0 NOT NULL,
  monto_aplicado_deuda numeric(12, 2) DEFAULT 0 NOT NULL,
  monto_reembolso numeric(12, 2) DEFAULT 0 NOT NULL,
  -- Garantía de los balones devuelta al cliente (aparte del valor de la venta).
  monto_garantia numeric(12, 2) DEFAULT 0 NOT NULL,
  id_medio_pago integer REFERENCES public.gen_lista_opciones (id),
  id_cuenta_bancaria integer,
  numero_operacion character varying(50),
  id_motivo integer REFERENCES public.gen_lista_opciones (id),
  observacion character varying(500),
  id_caja_gasto integer REFERENCES public.fin_caja_gasto (id),
  motivo_anulacion character varying(300),
  fecha_anulacion timestamp without time zone,
  id_usuario_anulacion integer,
  estado integer DEFAULT 1 NOT NULL,
  id_usuario_creacion integer,
  id_usuario_modificacion integer,
  fecha_creacion timestamp without time zone DEFAULT now(),
  fecha_modificacion timestamp without time zone DEFAULT now(),
  CONSTRAINT chk_ven_devolucion_montos CHECK (
    monto >= 0
    AND monto_aplicado_deuda >= 0
    AND monto_reembolso >= 0
    AND monto = monto_aplicado_deuda + monto_reembolso
  )
);

-- Bases donde la tabla ya existía.
ALTER TABLE public.ven_devolucion ADD COLUMN IF NOT EXISTS monto_garantia numeric(12, 2) DEFAULT 0 NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_ven_devolucion_codigo ON public.ven_devolucion USING btree (codigo);

CREATE INDEX IF NOT EXISTS idx_ven_devolucion_comprobante ON public.ven_devolucion USING btree (id_comprobante);

CREATE INDEX IF NOT EXISTS idx_ven_devolucion_fecha ON public.ven_devolucion USING btree (fecha);

CREATE INDEX IF NOT EXISTS idx_ven_devolucion_cliente ON public.ven_devolucion USING btree (id_cliente);


-- ==== tablas/ventas/ven_devolucion_detalle.sql ====
-- Líneas de una devolución: producto o gas que regresa, y si vuelve el balón de la línea
CREATE TABLE IF NOT EXISTS public.ven_devolucion_detalle (
  id serial PRIMARY KEY,
  id_devolucion integer NOT NULL REFERENCES public.ven_devolucion (id),
  id_comprobante_detalle integer NOT NULL REFERENCES public.ven_comprobante_detalle (id),
  id_producto integer NOT NULL REFERENCES public.pro_producto (id),
  id_balon integer REFERENCES public.bal_balon (id),
  devolver_balon boolean DEFAULT FALSE NOT NULL,
  -- Unidades del producto; en líneas con balón, cantidad de gas que regresa.
  cantidad numeric(12, 4) DEFAULT 0 NOT NULL,
  precio_unitario numeric(12, 6) DEFAULT 0 NOT NULL,
  importe numeric(12, 4) DEFAULT 0 NOT NULL,
  -- PRESTAMO | ALQUILER | VENDIDO: cómo estaba el balón al devolverse.
  situacion_balon character varying(20),
  -- Lo que hay que restaurar al anular (préstamo, alquiler o baja).
  datos_reversion jsonb,
  estado integer DEFAULT 1 NOT NULL,
  id_usuario_creacion integer,
  id_usuario_modificacion integer,
  fecha_creacion timestamp without time zone DEFAULT now(),
  fecha_modificacion timestamp without time zone DEFAULT now(),
  CONSTRAINT chk_ven_devolucion_detalle_cantidad CHECK (
    cantidad >= 0
    AND (cantidad > 0 OR devolver_balon)
  ),
  CONSTRAINT chk_ven_devolucion_detalle_balon CHECK (
    NOT devolver_balon OR id_balon IS NOT NULL
  )
);

CREATE INDEX IF NOT EXISTS idx_ven_devolucion_detalle_devolucion ON public.ven_devolucion_detalle USING btree (id_devolucion);

CREATE INDEX IF NOT EXISTS idx_ven_devolucion_detalle_cdet ON public.ven_devolucion_detalle USING btree (id_comprobante_detalle);


-- ==== seeds/ventas/devoluciones.sql ====
-- Catálogos y permisos del módulo de devoluciones (idempotente)
INSERT INTO gen_lista (id, nombre, descripcion, estado)
SELECT (SELECT COALESCE(MAX(id), 0) + 1 FROM gen_lista), 'MotivoDevolucion', 'Motivo de una devolución de cliente', 1
WHERE NOT EXISTS (SELECT 1 FROM gen_lista WHERE nombre = 'MotivoDevolucion');

SELECT setval('public.gen_lista_id_seq', GREATEST((SELECT MAX(id) FROM gen_lista), 1));

INSERT INTO gen_lista_opciones (id_lista, nombre, descripcion, estado)
SELECT l.id, v.nombre, v.descripcion, 1
FROM gen_lista l
CROSS JOIN (
  VALUES
    ('PRODUCTO_DEFECTUOSO', 'Producto defectuoso'),
    ('ERROR_DE_DESPACHO', 'Error de despacho'),
    ('CLIENTE_DESISTE', 'El cliente desiste de la compra'),
    ('OTRO', 'Otro motivo')
) AS v (nombre, descripcion)
WHERE l.nombre = 'MotivoDevolucion'
  AND NOT EXISTS (
    SELECT 1 FROM gen_lista_opciones o WHERE o.id_lista = l.id AND o.nombre = v.nombre
  );

INSERT INTO gen_lista_opciones (id_lista, nombre, descripcion, estado)
SELECT l.id, v.nombre, v.descripcion, 1
FROM gen_lista l
CROSS JOIN (
  VALUES
    ('TipoDocumentoRef', 'DEVOLUCION_VENTA', 'Devolución de venta (cliente)'),
    ('CategoriaGasto', 'DEVOLUCION_CLIENTE', 'Reembolso en efectivo por devolución de cliente'),
    ('MedioPago', 'AJUSTE_DEVOLUCION', 'Cancelación de cuenta por cobrar por devolución')
) AS v (lista, nombre, descripcion)
WHERE l.nombre = v.lista
  AND NOT EXISTS (
    SELECT 1 FROM gen_lista_opciones o WHERE o.id_lista = l.id AND o.nombre = v.nombre
  );

-- Medio interno (como AJUSTE_NC): cancela la cuenta por cobrar sin mover caja.
INSERT INTO fin_medio_pago_config (
  id_medio_pago, es_efectivo, afecta_caja, requiere_cuenta_bancaria,
  requiere_numero_operacion, es_credito, orden, estado
)
SELECT o.id, FALSE, FALSE, FALSE, FALSE, FALSE, 910, 1
FROM gen_lista l
JOIN gen_lista_opciones o ON o.id_lista = l.id AND o.nombre = 'AJUSTE_DEVOLUCION'
WHERE l.nombre = 'MedioPago'
ON CONFLICT (id_medio_pago) DO UPDATE
SET
  es_efectivo = FALSE,
  afecta_caja = FALSE,
  es_credito = FALSE,
  fecha_modificacion = NOW();

INSERT INTO auth_permisos (nombre, descripcion, estado)
SELECT v.nombre, v.descripcion, TRUE
FROM (
  VALUES
    ('devoluciones.listar', 'Listar devoluciones de clientes'),
    ('devoluciones.ver', 'Ver detalle de una devolución'),
    ('devoluciones.crear', 'Registrar devoluciones de clientes'),
    ('devoluciones.anular', 'Anular devoluciones de clientes')
) AS v (nombre, descripcion)
WHERE NOT EXISTS (SELECT 1 FROM auth_permisos p WHERE p.nombre = v.nombre);


-- ==== funciones/ventas/ven_cantidad_devuelta.sql ====
-- Cantidades ya devueltas (devoluciones vigentes) por línea y por producto de un comprobante
DROP FUNCTION IF EXISTS public.ven_cantidad_devuelta_linea (p_id_comprobante_detalle integer);

CREATE OR REPLACE FUNCTION public.ven_cantidad_devuelta_linea (
  p_id_comprobante_detalle integer
) RETURNS numeric LANGUAGE sql STABLE AS $function$
    SELECT COALESCE(SUM(dd.cantidad), 0)
    FROM ven_devolucion_detalle dd
    INNER JOIN ven_devolucion d ON d.id = dd.id_devolucion AND d.estado = 1
    WHERE dd.id_comprobante_detalle = p_id_comprobante_detalle
      AND dd.estado = 1;
$function$;

DROP FUNCTION IF EXISTS public.ven_cantidad_devuelta_producto (p_id_comprobante integer, p_id_producto integer);

CREATE OR REPLACE FUNCTION public.ven_cantidad_devuelta_producto (
  p_id_comprobante integer,
  p_id_producto integer
) RETURNS numeric LANGUAGE sql STABLE AS $function$
    SELECT COALESCE(SUM(dd.cantidad), 0)
    FROM ven_devolucion_detalle dd
    INNER JOIN ven_devolucion d ON d.id = dd.id_devolucion AND d.estado = 1
    WHERE d.id_comprobante = p_id_comprobante
      AND dd.id_producto = p_id_producto
      AND dd.estado = 1;
$function$;

-- Cantidad acreditada por notas de crédito vigentes (misma regla que ven_obtener_comprobante)
DROP FUNCTION IF EXISTS public.ven_cantidad_nc_producto (p_id_comprobante integer, p_id_producto integer);

CREATE OR REPLACE FUNCTION public.ven_cantidad_nc_producto (
  p_id_comprobante integer,
  p_id_producto integer
) RETURNS numeric LANGUAGE sql STABLE AS $function$
    SELECT COALESCE(SUM(nd.cantidad), 0)
    FROM ven_comprobante nc
    INNER JOIN gen_lista_opciones tc ON tc.id = nc.id_tipo_comprobante AND tc.descripcion = '07'
    INNER JOIN ven_comprobante_detalle nd
        ON nd.id_comprobante = nc.id AND nd.estado = 1 AND nd.id_producto = p_id_producto
    LEFT JOIN gen_lista_opciones es ON es.id = nc.id_estado_sunat
    WHERE nc.id_comprobante_origen = p_id_comprobante
      AND nc.estado = 1
      AND COALESCE(es.nombre, '') NOT IN ('BAJA');
$function$;

-- Códigos de las devoluciones vigentes de un comprobante (NULL si no tiene): la venta no se
-- edita, elimina ni convierte mientras tenga alguna.
DROP FUNCTION IF EXISTS public.ven_devoluciones_vigentes (p_id_comprobante integer);

CREATE OR REPLACE FUNCTION public.ven_devoluciones_vigentes (p_id_comprobante integer) RETURNS text LANGUAGE sql STABLE AS $function$
    SELECT string_agg(d.codigo, ', ' ORDER BY d.id)
    FROM ven_devolucion d
    WHERE d.id_comprobante = p_id_comprobante AND d.estado = 1
$function$;


-- ==== funciones/finanzas/fin_cancelar_cuenta_por_devolucion.sql ====
-- Descuenta de las cuentas por cobrar de una venta hasta p_monto por una devolución
-- (cuotas en orden): abono AJUSTE_DEVOLUCION (no mueve caja) con el motivo. Devuelve lo descontado.
DROP FUNCTION IF EXISTS public.fin_cancelar_cuenta_por_devolucion (
  p_id_comprobante integer,
  p_codigo_devolucion character varying,
  p_motivo character varying,
  p_fecha date,
  p_id_usuario integer
);
DROP FUNCTION IF EXISTS public.fin_cancelar_cuenta_por_devolucion (
  p_id_comprobante integer,
  p_monto numeric,
  p_codigo_devolucion character varying,
  p_motivo character varying,
  p_fecha date,
  p_id_usuario integer
);

CREATE OR REPLACE FUNCTION public.fin_cancelar_cuenta_por_devolucion (
  p_id_comprobante integer,
  p_monto numeric,
  p_codigo_devolucion character varying,
  p_motivo character varying DEFAULT NULL::character varying,
  p_fecha date DEFAULT NULL::date,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS numeric LANGUAGE plpgsql AS $function$
DECLARE
    v_id_medio INT;
    v_cuenta RECORD;
    v_total NUMERIC(12,2) := 0;
    v_padre INT;
    v_restante NUMERIC(12,2) := fin_redondear_monto(p_monto);
    v_aplicar NUMERIC(12,2);
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_id_comprobante IS NULL OR v_restante IS NULL OR v_restante <= 0 THEN
        RETURN 0;
    END IF;

    SELECT o.id INTO v_id_medio
    FROM gen_lista_opciones o
    JOIN gen_lista l ON l.id = o.id_lista AND l.nombre = 'MedioPago'
    WHERE UPPER(o.nombre) = 'AJUSTE_DEVOLUCION' AND o.estado = 1
    LIMIT 1;
    IF v_id_medio IS NULL THEN
        RAISE EXCEPTION
            'Falta el medio de pago AJUSTE_DEVOLUCION en el catálogo MedioPago (con fin_medio_pago_config.afecta_caja=false)'
            USING ERRCODE = '22023';
    END IF;

    -- Misma selección de cuentas que la nota de crédito: la cuenta simple o las cuotas del plan.
    FOR v_cuenta IN
        SELECT h.id, h.id_cuenta_padre, fin_redondear_monto(COALESCE(h.monto_saldo, 0)) AS saldo
        FROM fin_cuenta h
        WHERE h.estado = 1
          AND fin_redondear_monto(COALESCE(h.monto_saldo, 0)) > 0
          AND (
              (h.id_comprobante_venta = p_id_comprobante AND h.id_cuenta_padre IS NULL AND h.numero_cuotas_total IS NULL)
              OR h.id_cuenta_padre IN (
                  SELECT fc.id FROM fin_cuenta fc
                  WHERE fc.id_comprobante_venta = p_id_comprobante AND fc.estado = 1 AND fc.id_cuenta_padre IS NULL
              )
          )
        ORDER BY COALESCE(h.numero_cuota, 0), h.fecha_vencimiento, h.id
        FOR UPDATE
    LOOP
        EXIT WHEN v_restante <= 0;
        v_aplicar := LEAST(v_restante, v_cuenta.saldo);
        INSERT INTO fin_pago (
            id_cuenta, fecha_pago, monto, id_medio_pago,
            referencia, observacion, id_sucursal, id_usuario_creacion
        ) VALUES (
            v_cuenta.id,
            COALESCE(p_fecha, CURRENT_DATE),
            v_aplicar,
            v_id_medio,
            p_codigo_devolucion,
            LEFT(format('Descuento por devolución %s: %s', p_codigo_devolucion, COALESCE(NULLIF(TRIM(p_motivo), ''), 'sin motivo')), 500),
            fin_sucursal_de_cuenta(v_cuenta.id),
            p_id_usuario
        );

        UPDATE fin_cuenta
        SET monto_abonado = fin_redondear_monto(COALESCE(monto_abonado, 0) + v_aplicar),
            monto_saldo = fin_redondear_monto(GREATEST(COALESCE(monto_saldo, 0) - v_aplicar, 0)),
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE id = v_cuenta.id;

        v_padre := v_cuenta.id_cuenta_padre;
        IF v_padre IS NOT NULL THEN
            PERFORM fin_refrescar_cabecera_plan(v_padre);
        END IF;

        v_total := v_total + v_aplicar;
        v_restante := v_restante - v_aplicar;
    END LOOP;

    RETURN v_total;
END;
$function$;


-- ==== funciones/ventas/ven_obtener_comprobante_para_devolucion.sql ====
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


-- ==== funciones/ventas/ven_obtener_devolucion.sql ====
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


-- ==== funciones/ventas/ven_crear_devolucion.sql ====
-- Registra una devolución interna (sin SUNAT): reingresa productos, gas y balones,
-- y entrega el monto al cliente con un medio de pago; todo reembolso queda como gasto de la devolución.
-- La garantía de un balón prestado que regresa se devuelve con el mismo medio (movimiento
-- DEVOLUCION de la garantía, no es gasto); datos_reversion guarda el movimiento para anularlo.
DROP FUNCTION IF EXISTS public.ven_crear_devolucion (p_datos jsonb, p_id_usuario integer);

CREATE OR REPLACE FUNCTION public.ven_crear_devolucion (
  p_datos jsonb,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_id_comprobante INTEGER := NULLIF(p_datos->>'idComprobante', '')::INTEGER;
    v_fecha DATE := COALESCE(NULLIF(p_datos->>'fecha', '')::DATE, CURRENT_DATE);
    v_monto NUMERIC(12,2) := fin_redondear_monto(COALESCE(NULLIF(p_datos->>'monto', '')::NUMERIC, 0));
    v_id_medio INTEGER := NULLIF(p_datos->>'idMedioPago', '')::INTEGER;
    v_id_cuenta_bancaria INTEGER := NULLIF(p_datos->>'idCuentaBancaria', '')::INTEGER;
    v_numero_operacion VARCHAR := NULLIF(TRIM(p_datos->>'numeroOperacion'), '');
    v_observacion VARCHAR := NULLIF(TRIM(p_datos->>'observacion'), '');
    v_id_motivo INTEGER := NULLIF(p_datos->>'idMotivo', '')::INTEGER;
    v_id_almacen INTEGER;
    v_info JSON;
    v_comp JSON;
    v_linea_in JSONB;
    v_linea JSON;
    v_cantidad NUMERIC(12,4);
    v_devolver_balon BOOLEAN;
    v_lineas_validas JSONB := '[]'::JSONB;
    v_aplicado NUMERIC(12,2);
    v_reembolso NUMERIC(12,2);
    v_es_efectivo BOOLEAN := FALSE;
    v_id_gasto INTEGER;
    v_err TEXT;
    v_id INTEGER;
    v_codigo VARCHAR;
    v_ref_comp VARCHAR;
    v_id_det INTEGER;
    v_r JSON;
    v_reversion JSONB;
    v_id_cliente INTEGER;
    v_id_sucursal INTEGER;
    v_glosa VARCHAR(300);
    v_id_estado_devuelto INTEGER;
    v_id_estado_finalizado INTEGER;
    v_balon RECORD;
    v_saldo NUMERIC(12,2);
    v_gar_linea NUMERIC(12,2);
    v_garantia_total NUMERIC(12,2) := 0;
    v_id_garantia INTEGER;
    v_id_mov_garantia INTEGER;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF v_id_comprobante IS NULL THEN
        RETURN json_build_object('error', 'Indica el comprobante de la devolución', 'registro', NULL);
    END IF;

    -- Serializa devoluciones concurrentes del mismo comprobante antes de leer saldos.
    PERFORM 1 FROM ven_comprobante WHERE id = v_id_comprobante FOR UPDATE;

    v_info := ven_obtener_comprobante_para_devolucion(v_id_comprobante);
    IF v_info->>'error' IS NOT NULL THEN
        RETURN v_info;
    END IF;
    v_comp := v_info->'registro'->'comprobante';
    v_id_cliente := (v_comp->>'idCliente')::INTEGER;
    v_id_sucursal := NULLIF(v_comp->>'idSucursal', '')::INTEGER;
    v_id_almacen := COALESCE(NULLIF(p_datos->>'idAlmacen', '')::INTEGER, NULLIF(v_comp->>'idAlmacen', '')::INTEGER);
    v_ref_comp := (v_comp->>'serie') || '-' || (v_comp->>'numero');

    -- Validación de líneas contra los máximos calculados.
    FOR v_linea_in IN SELECT value FROM jsonb_array_elements(COALESCE(p_datos->'lineas', '[]'::JSONB))
    LOOP
        v_cantidad := COALESCE(NULLIF(v_linea_in->>'cantidad', '')::NUMERIC, 0);
        v_devolver_balon := COALESCE((v_linea_in->>'devolverBalon')::BOOLEAN, FALSE);
        v_gar_linea := fin_redondear_monto(COALESCE(NULLIF(v_linea_in->>'montoGarantia', '')::NUMERIC, 0));
        IF v_gar_linea < 0 THEN
            RETURN json_build_object('error', 'La garantía a devolver no puede ser negativa', 'registro', NULL);
        END IF;
        IF v_gar_linea > 0 AND NOT v_devolver_balon THEN
            RETURN json_build_object('error', 'La garantía solo se devuelve junto con su balón: marca el balón que regresa', 'registro', NULL);
        END IF;
        IF v_cantidad = 0 AND NOT v_devolver_balon THEN
            CONTINUE;
        END IF;

        SELECT l.value INTO v_linea
        FROM json_array_elements(v_info->'registro'->'lineas') AS l(value)
        WHERE (l.value->>'idComprobanteDetalle')::INTEGER = NULLIF(v_linea_in->>'idComprobanteDetalle', '')::INTEGER;

        IF v_linea IS NULL THEN
            RETURN json_build_object('error', format('La línea %s no pertenece al comprobante', v_linea_in->>'idComprobanteDetalle'), 'registro', NULL);
        END IF;
        IF v_lineas_validas @> jsonb_build_array(jsonb_build_object('idComprobanteDetalle', (v_linea->>'idComprobanteDetalle')::INTEGER)) THEN
            RETURN json_build_object('error', format('La línea de %s está repetida', v_linea->>'descripcion'), 'registro', NULL);
        END IF;
        IF v_cantidad < 0 THEN
            RETURN json_build_object('error', format('La cantidad de %s no puede ser negativa', v_linea->>'descripcion'), 'registro', NULL);
        END IF;
        IF v_cantidad > (v_linea->>'cantidadMax')::NUMERIC THEN
            RETURN json_build_object('error', format('La cantidad de %s no puede superar %s', v_linea->>'descripcion', (v_linea->>'cantidadMax')::NUMERIC), 'registro', NULL);
        END IF;
        IF v_devolver_balon AND NOT COALESCE((v_linea->>'puedeDevolverBalon')::BOOLEAN, FALSE) THEN
            RETURN json_build_object('error', format('El balón %s no se puede devolver (%s)',
                COALESCE(v_linea->>'codigoBalon', '?'), COALESCE(v_linea->>'situacionBalon', 'sin balón')), 'registro', NULL);
        END IF;

        IF v_gar_linea > 0 AND json_typeof(v_linea->'garantia') IS DISTINCT FROM 'object' THEN
            RETURN json_build_object('error', format('El balón %s no tiene garantía por devolver', COALESCE(v_linea->>'codigoBalon', '?')), 'registro', NULL);
        END IF;
        IF v_gar_linea > (v_linea->'garantia'->>'saldo')::NUMERIC THEN
            RETURN json_build_object('error', format('La garantía del balón %s no puede superar S/ %s',
                COALESCE(v_linea->>'codigoBalon', '?'), to_char((v_linea->'garantia'->>'saldo')::NUMERIC, 'FM999999990.00')), 'registro', NULL);
        END IF;
        v_garantia_total := v_garantia_total + v_gar_linea;

        v_lineas_validas := v_lineas_validas || jsonb_build_array(
            (v_linea::JSONB) || jsonb_build_object('cantidad', v_cantidad, 'devolverBalon', v_devolver_balon, 'montoGarantia', v_gar_linea)
        );
    END LOOP;

    -- El gas solo vuelve dentro de un balón: si regresa gas de un producto, al menos uno
    -- de sus balones de esta venta debe volver en la misma devolución.
    SELECT g.value->>'descripcion' INTO v_err
    FROM jsonb_array_elements(v_lineas_validas) g
    WHERE NULLIF(g.value->>'idBalon', '') IS NOT NULL
      AND (g.value->>'cantidad')::NUMERIC > 0
      AND NOT EXISTS (
          SELECT 1 FROM jsonb_array_elements(v_lineas_validas) b
          WHERE b.value->>'idProducto' = g.value->>'idProducto'
            AND (b.value->>'devolverBalon')::BOOLEAN
      )
    LIMIT 1;
    IF v_err IS NOT NULL THEN
        RETURN json_build_object(
            'error', format('Para devolver gas de %s marca al menos un balón en el que regresa', v_err),
            'registro', NULL
        );
    END IF;

    -- Venta a crédito: el valor de lo que regresa se descuenta primero de la cuenta por
    -- cobrar (hasta su saldo). El dinero para el cliente nunca supera lo que pagó:
    -- lo que aún debe no se le devuelve. monto = deuda descontada + dinero entregado.
    v_saldo := COALESCE((v_comp->>'saldoPendiente')::NUMERIC, 0);
    v_aplicado := LEAST(v_saldo, COALESCE((
        SELECT ROUND(SUM((l.value->>'cantidad')::NUMERIC * COALESCE((l.value->>'precioUnitario')::NUMERIC, 0)), 2)
        FROM jsonb_array_elements(v_lineas_validas) l
    ), 0));
    v_reembolso := v_monto;

    IF jsonb_array_length(v_lineas_validas) = 0 AND v_monto <= 0 AND v_aplicado <= 0 THEN
        RETURN json_build_object('error', 'Indica al menos un ítem o un monto de devolución', 'registro', NULL);
    END IF;
    IF v_monto < 0 THEN
        RETURN json_build_object('error', 'El monto no puede ser negativo', 'registro', NULL);
    END IF;
    IF v_monto > GREATEST((v_comp->>'montoDevolvibleMax')::NUMERIC - v_saldo, 0) THEN
        RETURN json_build_object('error', CASE WHEN v_saldo > 0
            THEN format('El dinero para el cliente no puede superar S/ %s: lo que aún debe de la venta (S/ %s) no se le devuelve',
                to_char(GREATEST((v_comp->>'montoDevolvibleMax')::NUMERIC - v_saldo, 0), 'FM999999990.00'), to_char(v_saldo, 'FM999999990.00'))
            ELSE format('El monto no puede superar S/ %s', to_char((v_comp->>'montoDevolvibleMax')::NUMERIC, 'FM999999990.00')) END, 'registro', NULL);
    END IF;
    IF jsonb_array_length(v_lineas_validas) > 0 AND v_id_almacen IS NULL THEN
        RETURN json_build_object('error', 'Indica el almacén donde reingresa la mercadería', 'registro', NULL);
    END IF;

    IF v_reembolso > 0 OR v_garantia_total > 0 THEN
        IF v_id_medio IS NULL THEN
            RETURN json_build_object('error', 'Elige el medio de pago del reembolso', 'registro', NULL);
        END IF;
        v_err := fin_validar_cuenta_medio_pago(v_id_medio, v_id_cuenta_bancaria);
        IF v_err IS NOT NULL THEN
            RETURN json_build_object('error', v_err, 'registro', NULL);
        END IF;
        v_es_efectivo := fin_medio_pago_flag(v_id_medio, 'ES_EFECTIVO');
        -- La devolución de una garantía siempre va en una caja abierta (como en Garantías).
        IF v_garantia_total > 0 THEN
            v_err := fin_caja_assert_abierta(v_fecha, v_id_sucursal);
            IF v_err IS NOT NULL THEN
                RETURN json_build_object('error', format('Para devolver la garantía debe haber una caja abierta en la sucursal. %s', v_err), 'registro', NULL);
            END IF;
        END IF;
        IF v_reembolso > 0 AND v_es_efectivo THEN
            v_err := fin_caja_assert_abierta(v_fecha, v_id_sucursal);
            IF v_err IS NOT NULL THEN
                RETURN json_build_object('error', format('Para devolver en efectivo debe haber una caja abierta en la sucursal. %s', v_err), 'registro', NULL);
            END IF;
        END IF;
    ELSE
        v_id_medio := NULL;
        v_id_cuenta_bancaria := NULL;
        v_numero_operacion := NULL;
    END IF;

    SELECT lo.id INTO v_id_estado_devuelto
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoPrestamoDetalle' AND lo.nombre = 'DEVUELTO' AND lo.estado = 1 LIMIT 1;
    SELECT lo.id INTO v_id_estado_finalizado
    FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
    WHERE l.nombre = 'EstadoAlquiler' AND lo.nombre = 'FINALIZADO' AND lo.estado = 1 LIMIT 1;

    BEGIN
        v_codigo := 'DEV-' || lpad(nextval('public.ven_devolucion_codigo_seq')::TEXT, 6, '0');
        v_glosa := LEFT(format('Devolución %s (%s)', v_codigo, v_ref_comp), 300);

        INSERT INTO ven_devolucion (
            codigo, id_comprobante, id_cliente, id_sucursal, id_almacen, fecha,
            monto, monto_aplicado_deuda, monto_reembolso, monto_garantia, id_medio_pago, id_cuenta_bancaria,
            numero_operacion, id_motivo, observacion, estado, id_usuario_creacion, id_usuario_modificacion
        ) VALUES (
            v_codigo, v_id_comprobante, v_id_cliente, v_id_sucursal, v_id_almacen, v_fecha,
            v_monto + v_aplicado, v_aplicado, v_reembolso, v_garantia_total, v_id_medio, v_id_cuenta_bancaria,
            v_numero_operacion, v_id_motivo, LEFT(v_observacion, 500), 1, p_id_usuario, p_id_usuario
        )
        RETURNING id INTO v_id;

        FOR v_linea_in IN SELECT value FROM jsonb_array_elements(v_lineas_validas)
        LOOP
            v_cantidad := (v_linea_in->>'cantidad')::NUMERIC;
            v_devolver_balon := (v_linea_in->>'devolverBalon')::BOOLEAN;
            v_reversion := NULL;

            INSERT INTO ven_devolucion_detalle (
                id_devolucion, id_comprobante_detalle, id_producto, id_balon, devolver_balon,
                cantidad, precio_unitario, importe, situacion_balon, estado,
                id_usuario_creacion, id_usuario_modificacion
            ) VALUES (
                v_id,
                (v_linea_in->>'idComprobanteDetalle')::INTEGER,
                (v_linea_in->>'idProducto')::INTEGER,
                NULLIF(v_linea_in->>'idBalon', '')::INTEGER,
                v_devolver_balon,
                v_cantidad,
                COALESCE((v_linea_in->>'precioUnitario')::NUMERIC, 0),
                ROUND(v_cantidad * COALESCE((v_linea_in->>'precioUnitario')::NUMERIC, 0), 4),
                CASE WHEN v_devolver_balon THEN v_linea_in->>'situacionBalon' END,
                1, p_id_usuario, p_id_usuario
            )
            RETURNING id INTO v_id_det;

            -- Producto o gas que regresa al stock.
            IF v_cantidad > 0
               AND ven_producto_mueve_kardex_venta((v_linea_in->>'idProducto')::INTEGER, v_linea_in->>'descripcion')
            THEN
                v_r := inv_registrar_movimiento(
                    p_naturaleza => 'PRODUCTO',
                    p_codigo_tipo_movimiento => 'INGRESO',
                    p_fecha => LOCALTIMESTAMP,
                    p_id_producto => (v_linea_in->>'idProducto')::INTEGER,
                    p_cantidad => v_cantidad,
                    p_id_almacen_origen => v_id_almacen,
                    p_codigo_tipo_documento_origen => 'DEVOLUCION_VENTA',
                    p_id_documento_origen => v_id,
                    p_id_documento_detalle => v_id_det,
                    p_glosa => v_glosa,
                    p_id_usuario_auditoria => p_id_usuario
                );
                PERFORM ven_raise_si_error(v_r);
            END IF;

            IF v_devolver_balon THEN
                SELECT b.id, b.id_estado_balon, b.id_almacen, b.id_cliente_ubicacion
                INTO v_balon
                FROM bal_balon b WHERE b.id = (v_linea_in->>'idBalon')::INTEGER
                FOR UPDATE;

                IF v_linea_in->>'situacionBalon' = 'VENDIDO' THEN
                    v_reversion := jsonb_build_object(
                        'tipo', 'VENDIDO',
                        'idEstadoBalon', v_balon.id_estado_balon,
                        'idAlmacen', v_balon.id_almacen,
                        'idClienteUbicacion', v_balon.id_cliente_ubicacion,
                        'idBaja', (
                            SELECT bb.id FROM bal_baja_balon bb
                            JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja AND mb.nombre = 'VENDIDO'
                            WHERE bb.estado = 1 AND bb.estado_aprobacion = 'APROBADA'
                              AND bb.id_balon = v_balon.id AND bb.id_comprobante_venta = v_id_comprobante
                            ORDER BY bb.id DESC LIMIT 1
                        )
                    );
                    v_r := bal_restaurar_balon(v_balon.id, p_id_usuario, v_glosa, v_id_almacen);
                    PERFORM ven_raise_si_error(v_r);
                ELSIF v_linea_in->>'situacionBalon' = 'PRESTAMO' THEN
                    SELECT jsonb_build_object(
                        'tipo', 'PRESTAMO',
                        'idPrestamoDetalle', pd.id,
                        'idEstadoDetalle', pd.id_estado,
                        'idPrestamo', p.id,
                        'idEstadoPrestamo', p.id_estado,
                        'fechaRetornoReal', p.fecha_retorno_real
                    )
                    INTO v_reversion
                    FROM bal_prestamo p
                    JOIN bal_prestamo_detalle pd ON pd.id_prestamo = p.id AND pd.estado = 1
                    WHERE p.estado = 1 AND p.id_comprobante_venta = v_id_comprobante
                      AND pd.id_balon = v_balon.id AND pd.fecha_devolucion IS NULL
                    ORDER BY pd.id DESC LIMIT 1
                    FOR UPDATE OF pd;
                ELSIF v_linea_in->>'situacionBalon' = 'ALQUILER' THEN
                    SELECT jsonb_build_object(
                        'tipo', 'ALQUILER',
                        'idAlquiler', al.id,
                        'idEstadoAlquiler', al.id_estado,
                        'fechaFinReal', al.fecha_fin_real
                    )
                    INTO v_reversion
                    FROM bal_alquiler al
                    WHERE al.estado = 1 AND al.id_comprobante_venta = v_id_comprobante
                    ORDER BY al.id DESC LIMIT 1
                    FOR UPDATE;
                END IF;

                v_r := inv_registrar_movimiento(
                    p_naturaleza => 'BALON',
                    p_codigo_tipo_movimiento => 'ENTRADA_DEVOLUCION',
                    p_fecha => LOCALTIMESTAMP,
                    p_id_balon => v_balon.id,
                    p_cantidad => 1,
                    p_id_almacen_destino => v_id_almacen,
                    p_id_cliente => v_id_cliente,
                    p_codigo_tipo_documento_origen => 'DEVOLUCION_VENTA',
                    p_id_documento_origen => v_id,
                    p_id_documento_detalle => v_id_det,
                    p_glosa => v_glosa,
                    p_id_usuario_auditoria => p_id_usuario,
                    p_forzar => TRUE
                );
                PERFORM ven_raise_si_error(v_r);

                IF v_reversion->>'tipo' = 'PRESTAMO' THEN
                    UPDATE bal_prestamo_detalle
                    SET fecha_devolucion = v_fecha,
                        id_estado = COALESCE(v_id_estado_devuelto, id_estado),
                        observacion = LEFT(CONCAT_WS(' | ', NULLIF(TRIM(observacion), ''), v_glosa), 500),
                        id_usuario_modificacion = p_id_usuario,
                        fecha_modificacion = NOW()
                    WHERE id = (v_reversion->>'idPrestamoDetalle')::INTEGER;
                    PERFORM bal_prestamo_cerrar_si_completo((v_reversion->>'idPrestamo')::INTEGER, v_fecha, p_id_usuario);

                    -- Garantía del balón: se devuelve con el medio de la devolución.
                    IF (v_linea_in->>'montoGarantia')::NUMERIC > 0 THEN
                        v_id_garantia := (v_linea_in->'garantia'->>'id')::INTEGER;
                        v_r := ven_devolver_garantia(
                            v_id_garantia, (v_linea_in->>'montoGarantia')::NUMERIC, v_id_comprobante, v_fecha,
                            NULL, p_id_usuario, v_id_medio, v_id_cuenta_bancaria, v_numero_operacion
                        );
                        PERFORM ven_raise_si_error(v_r);
                        SELECT MAX(gm.id) INTO v_id_mov_garantia
                        FROM ven_garantia_movimiento gm
                        WHERE gm.id_garantia = v_id_garantia AND gm.estado = 1;
                        UPDATE ven_garantia_movimiento
                        SET observacion = LEFT('Devolución de garantía por ' || v_glosa, 500)
                        WHERE id = v_id_mov_garantia;
                        v_reversion := v_reversion || jsonb_build_object('garantia', jsonb_build_object(
                            'idGarantia', v_id_garantia,
                            'idMovimiento', v_id_mov_garantia,
                            'monto', (v_linea_in->>'montoGarantia')::NUMERIC
                        ));
                    END IF;
                ELSIF v_reversion->>'tipo' = 'ALQUILER' THEN
                    UPDATE bal_alquiler
                    SET fecha_fin_real = COALESCE(fecha_fin_real, v_fecha),
                        id_estado = COALESCE(v_id_estado_finalizado, id_estado),
                        id_usuario_modificacion = p_id_usuario,
                        fecha_modificacion = NOW()
                    WHERE id = (v_reversion->>'idAlquiler')::INTEGER;
                END IF;

                UPDATE ven_devolucion_detalle SET datos_reversion = v_reversion WHERE id = v_id_det;
            END IF;
        END LOOP;

        IF v_reembolso > 0 AND v_es_efectivo THEN
            v_r := fin_crear_caja_gasto(
                v_fecha,
                LEFT(v_glosa, 200),
                v_reembolso,
                v_id_medio,
                (SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
                  WHERE l.nombre = 'CategoriaGasto' AND lo.nombre = 'DEVOLUCION_CLIENTE' AND lo.estado = 1 LIMIT 1),
                v_numero_operacion,
                v_observacion,
                NULL,
                p_id_usuario,
                v_id_sucursal,
                v_id_cuenta_bancaria
            );
            PERFORM ven_raise_si_error(v_r);
            UPDATE ven_devolucion SET id_caja_gasto = (v_r->'registro'->>'id')::INTEGER WHERE id = v_id;
        ELSIF v_reembolso > 0 THEN
            -- Yape, transferencia, etc.: también es gasto de la devolución, pero no exige caja
            -- abierta (como los cobros sin efectivo). Va en la sesión de su fecha si existe y,
            -- si esa caja ya cerró, se recalcula su arqueo.
            INSERT INTO fin_caja_gasto (
                id_sesion, fecha, concepto, monto, id_medio_pago, id_categoria_gasto,
                numero_operacion, observacion, id_cuenta_bancaria, id_usuario_creacion
            ) VALUES (
                (SELECT s.id FROM fin_caja_sesion s
                  WHERE s.estado = 1 AND s.fecha = v_fecha
                    AND COALESCE(s.id_sucursal, 0) = COALESCE(v_id_sucursal, 0)
                  ORDER BY s.id DESC LIMIT 1),
                v_fecha, LEFT(v_glosa, 200), v_reembolso, v_id_medio,
                (SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
                  WHERE l.nombre = 'CategoriaGasto' AND lo.nombre = 'DEVOLUCION_CLIENTE' AND lo.estado = 1 LIMIT 1),
                NULLIF(TRIM(v_numero_operacion), ''), NULLIF(TRIM(v_observacion), ''),
                v_id_cuenta_bancaria, p_id_usuario
            )
            RETURNING id INTO v_id_gasto;
            UPDATE ven_devolucion SET id_caja_gasto = v_id_gasto WHERE id = v_id;
            PERFORM fin_caja_refrescar_cerrada(
                v_fecha, v_id_sucursal, v_reembolso,
                'Se registró el reembolso de la devolución ' || v_codigo, p_id_usuario
            );
        END IF;

        -- Descuenta de la cuenta por cobrar el valor de lo que regresa, con el motivo
        -- (abono AJUSTE_DEVOLUCION, no mueve caja).
        IF v_aplicado > 0 AND fin_cancelar_cuenta_por_devolucion(
            v_id_comprobante,
            v_aplicado,
            v_codigo,
            COALESCE(
                (SELECT COALESCE(NULLIF(TRIM(lo.descripcion), ''), lo.nombre) FROM gen_lista_opciones lo WHERE lo.id = v_id_motivo),
                NULLIF(TRIM(v_observacion), '')
            ),
            v_fecha,
            p_id_usuario
        ) <> v_aplicado THEN
            RAISE EXCEPTION 'El saldo de la cuenta por cobrar cambió mientras se registraba: vuelve a intentarlo';
        END IF;
    EXCEPTION WHEN raise_exception THEN
        RETURN json_build_object('error', SQLERRM, 'registro', NULL);
    END;

    RETURN ven_obtener_devolucion(v_id);
END;
$function$;


-- ==== funciones/ventas/ven_anular_devolucion.sql ====
-- Anula una devolución: revierte inventario y balones, restaura préstamo/alquiler/baja,
-- vuelve a dejar pendiente la cuenta por cobrar que canceló
-- anula el gasto del reembolso (solo en efectivo la caja del gasto debe seguir abierta)
-- y deshace la devolución de garantía que hizo (la garantía recupera su saldo).
DROP FUNCTION IF EXISTS public.ven_anular_devolucion (p_id integer, p_motivo character varying, p_id_usuario integer);

CREATE OR REPLACE FUNCTION public.ven_anular_devolucion (
  p_id integer,
  p_motivo character varying,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_dev RECORD;
    v_det RECORD;
    v_estado_caja VARCHAR;
    v_gasto_efectivo BOOLEAN := FALSE;
    v_gasto fin_caja_gasto%ROWTYPE;
    v_codigo_usado VARCHAR;
    v_r JSON;
    v_rev JSONB;
    v_pago RECORD;
    v_mov RECORD;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF NULLIF(TRIM(p_motivo), '') IS NULL THEN
        RETURN json_build_object('error', 'Indica el motivo de la anulación', 'registro', NULL);
    END IF;

    SELECT * INTO v_dev FROM ven_devolucion WHERE id = p_id FOR UPDATE;
    IF NOT FOUND OR v_dev.estado <> 1 THEN
        RETURN json_build_object('error', 'La devolución no existe o ya fue anulada', 'registro', NULL);
    END IF;

    -- Un balón devuelto que ya se movió en otra operación no se puede regresar al cliente.
    SELECT b.codigo_balon INTO v_codigo_usado
    FROM ven_devolucion_detalle dd
    JOIN bal_balon b ON b.id = dd.id_balon
    WHERE dd.id_devolucion = p_id AND dd.estado = 1 AND dd.devolver_balon
      AND EXISTS (
          SELECT 1 FROM inv_movimiento m
          WHERE m.estado = 1 AND m.naturaleza = 'BALON' AND m.id_balon = dd.id_balon
            AND m.id > (
                SELECT COALESCE(MAX(md.id), 0) FROM inv_movimiento md
                WHERE md.estado = 1 AND md.naturaleza = 'BALON' AND md.id_balon = dd.id_balon
                  AND md.id_documento_origen = p_id
                  AND md.id_tipo_documento_origen = (
                      SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
                      WHERE l.nombre = 'TipoDocumentoRef' AND lo.nombre = 'DEVOLUCION_VENTA' LIMIT 1
                  )
            )
      )
    LIMIT 1;
    IF v_codigo_usado IS NOT NULL THEN
        RETURN json_build_object('error', format('El balón %s ya se usó en otra operación; no se puede anular', v_codigo_usado), 'registro', NULL);
    END IF;

    SELECT * INTO v_gasto FROM fin_caja_gasto WHERE id = v_dev.id_caja_gasto;
    v_gasto_efectivo := v_gasto.id IS NOT NULL AND fin_medio_pago_flag(v_gasto.id_medio_pago, 'ES_EFECTIVO');

    -- Solo el reembolso en efectivo exige que su caja siga abierta.
    IF v_gasto_efectivo THEN
        SELECT UPPER(est.nombre) INTO v_estado_caja
        FROM fin_caja_gasto g
        JOIN fin_caja_sesion s ON s.id = g.id_sesion AND s.estado = 1
        JOIN gen_lista_opciones est ON est.id = s.id_estado
        WHERE g.id = v_dev.id_caja_gasto;
        IF v_estado_caja IS DISTINCT FROM 'ABIERTA' THEN
            RETURN json_build_object(
                'error', 'La caja donde se pagó el reembolso en efectivo ya cerró; para anular la devolución la caja debe estar abierta',
                'registro', NULL
            );
        END IF;
    END IF;

    -- La garantía devuelta en efectivo exige que la caja de ese día siga abierta.
    SELECT gm.fecha INTO v_mov
    FROM ven_devolucion_detalle dd
    JOIN ven_garantia_movimiento gm ON gm.id = (dd.datos_reversion->'garantia'->>'idMovimiento')::INTEGER AND gm.estado = 1
    WHERE dd.id_devolucion = p_id AND dd.estado = 1
      AND fin_medio_pago_flag(gm.id_medio_pago, 'ES_EFECTIVO')
      AND fin_caja_assert_abierta(gm.fecha, gm.id_sucursal) IS NOT NULL
    LIMIT 1;
    IF FOUND THEN
        RETURN json_build_object(
            'error', 'La caja donde se devolvió la garantía en efectivo ya cerró; para anular la devolución la caja debe estar abierta',
            'registro', NULL
        );
    END IF;

    BEGIN
        v_r := inv_revertir_por_documento('DEVOLUCION_VENTA', p_id, p_id_usuario);
        PERFORM ven_raise_si_error(v_r);

        FOR v_det IN
            SELECT dd.id, dd.id_balon, dd.datos_reversion
            FROM ven_devolucion_detalle dd
            WHERE dd.id_devolucion = p_id AND dd.estado = 1 AND dd.devolver_balon AND dd.datos_reversion IS NOT NULL
        LOOP
            v_rev := v_det.datos_reversion;
            IF v_rev->>'tipo' = 'PRESTAMO' THEN
                UPDATE bal_prestamo_detalle
                SET fecha_devolucion = NULL,
                    id_estado = NULLIF(v_rev->>'idEstadoDetalle', '')::INTEGER,
                    id_usuario_modificacion = p_id_usuario,
                    fecha_modificacion = NOW()
                WHERE id = (v_rev->>'idPrestamoDetalle')::INTEGER;
                UPDATE bal_prestamo
                SET id_estado = NULLIF(v_rev->>'idEstadoPrestamo', '')::INTEGER,
                    fecha_retorno_real = NULLIF(v_rev->>'fechaRetornoReal', '')::DATE,
                    id_usuario_modificacion = p_id_usuario,
                    fecha_modificacion = NOW()
                WHERE id = (v_rev->>'idPrestamo')::INTEGER;

                -- La garantía devuelta con este balón recupera su saldo.
                SELECT gm.* INTO v_mov
                FROM ven_garantia_movimiento gm
                WHERE gm.id = NULLIF(v_rev->'garantia'->>'idMovimiento', '')::INTEGER AND gm.estado = 1
                FOR UPDATE;
                IF FOUND THEN
                    UPDATE ven_garantia_movimiento
                    SET estado = 0, id_usuario_modificacion = p_id_usuario, fecha_modificacion = NOW()
                    WHERE id = v_mov.id;
                    UPDATE ven_garantia
                    SET monto_devuelto = GREATEST(monto_devuelto - v_mov.monto, 0),
                        monto_saldo = monto_saldo + v_mov.monto,
                        id_usuario_modificacion = p_id_usuario,
                        fecha_modificacion = NOW()
                    WHERE id = v_mov.id_garantia;
                    UPDATE ven_garantia g
                    SET id_estado = COALESCE((
                            SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
                            WHERE l.nombre = 'EstadoGarantia' AND lo.estado = 1
                              AND lo.nombre = CASE
                                  WHEN g.monto_saldo <= 0 AND g.monto_transferido > 0 THEN 'TRANSFERIDA'
                                  WHEN g.monto_saldo <= 0 THEN 'DEVUELTA'
                                  WHEN g.monto_devuelto > 0 OR g.monto_transferido > 0 THEN 'PARCIAL'
                                  ELSE 'ACTIVA'
                              END
                            LIMIT 1
                        ), g.id_estado),
                        fecha_reembolso = CASE WHEN g.monto_saldo <= 0 THEN g.fecha_reembolso END
                    WHERE g.id = v_mov.id_garantia;
                    IF NOT fin_medio_pago_flag(v_mov.id_medio_pago, 'ES_EFECTIVO') THEN
                        PERFORM fin_caja_refrescar_cerrada(
                            v_mov.fecha, v_mov.id_sucursal, v_mov.monto,
                            'Se anuló la devolución de garantía de ' || v_dev.codigo, p_id_usuario
                        );
                    END IF;
                END IF;
            ELSIF v_rev->>'tipo' = 'ALQUILER' THEN
                UPDATE bal_alquiler
                SET id_estado = NULLIF(v_rev->>'idEstadoAlquiler', '')::INTEGER,
                    fecha_fin_real = NULLIF(v_rev->>'fechaFinReal', '')::DATE,
                    id_usuario_modificacion = p_id_usuario,
                    fecha_modificacion = NOW()
                WHERE id = (v_rev->>'idAlquiler')::INTEGER;
            ELSIF v_rev->>'tipo' = 'VENDIDO' THEN
                UPDATE bal_balon
                SET id_estado_balon = (v_rev->>'idEstadoBalon')::INTEGER,
                    id_almacen = NULLIF(v_rev->>'idAlmacen', '')::INTEGER,
                    id_cliente_ubicacion = NULLIF(v_rev->>'idClienteUbicacion', '')::INTEGER,
                    id_usuario_modificacion = p_id_usuario,
                    fecha_modificacion = NOW()
                WHERE id = v_det.id_balon;
                IF NULLIF(v_rev->>'idBaja', '') IS NOT NULL THEN
                    UPDATE bal_baja_balon
                    SET estado_aprobacion = 'APROBADA',
                        id_usuario_modificacion = p_id_usuario,
                        fecha_modificacion = NOW()
                    WHERE id = (v_rev->>'idBaja')::INTEGER;
                END IF;
                PERFORM bal_registrar_estado_historial(
                    v_det.id_balon, 'BAJA_APROBADA', NULLIF(v_rev->>'idBaja', '')::INTEGER, NULL,
                    NULL, (v_rev->>'idEstadoBalon')::INTEGER,
                    LEFT(format('Anulación de la devolución %s: el cilindro vuelve a figurar como vendido', v_dev.codigo), 500),
                    p_id_usuario, NOW()
                );
            END IF;
        END LOOP;

        -- La cuenta por cobrar cancelada por esta devolución vuelve a quedar pendiente.
        FOR v_pago IN
            SELECT p.id
            FROM fin_pago p
            JOIN gen_lista_opciones mp ON mp.id = p.id_medio_pago AND mp.nombre = 'AJUSTE_DEVOLUCION'
            WHERE p.estado = 1 AND p.referencia = v_dev.codigo
        LOOP
            v_r := fin_anular_pago(v_pago.id, NULL, p_id_usuario);
            PERFORM ven_raise_si_error(v_r);
        END LOOP;

        IF v_gasto_efectivo THEN
            v_r := fin_eliminar_caja_gasto(v_dev.id_caja_gasto, p_id_usuario);
            PERFORM ven_raise_si_error(v_r);
        ELSIF v_gasto.id IS NOT NULL AND v_gasto.estado = 1 THEN
            UPDATE fin_caja_gasto
            SET estado = 0, id_usuario_modificacion = p_id_usuario, fecha_modificacion = NOW()
            WHERE id = v_gasto.id;
            PERFORM fin_caja_refrescar_cerrada(
                v_gasto.fecha,
                (SELECT s.id_sucursal FROM fin_caja_sesion s WHERE s.id = v_gasto.id_sesion),
                v_gasto.monto,
                'Se anuló el reembolso de la devolución ' || v_dev.codigo, p_id_usuario
            );
        END IF;

        UPDATE ven_devolucion
        SET estado = 0,
            motivo_anulacion = LEFT(TRIM(p_motivo), 300),
            fecha_anulacion = NOW(),
            id_usuario_anulacion = p_id_usuario,
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE id = p_id;
    EXCEPTION WHEN raise_exception THEN
        RETURN json_build_object('error', SQLERRM, 'registro', NULL);
    END;

    RETURN ven_obtener_devolucion(p_id);
END;
$function$;


-- ==== funciones/ventas/ven_listar_devoluciones.sql ====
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


-- ==== funciones/dashboard/dash_devoluciones.sql ====
-- Dashboard: total y cantidad de devoluciones vigentes en un rango
DROP FUNCTION IF EXISTS public.dash_devoluciones (
  p_fecha_desde date,
  p_fecha_hasta date,
  p_id_cliente integer
);

CREATE OR REPLACE FUNCTION public.dash_devoluciones (
  p_fecha_desde date DEFAULT NULL::date,
  p_fecha_hasta date DEFAULT NULL::date,
  p_id_cliente integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_total NUMERIC(14,2);
    v_cantidad INTEGER;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT COALESCE(SUM(d.monto), 0), COUNT(*)
    INTO v_total, v_cantidad
    FROM ven_devolucion d
    WHERE d.estado = 1
      AND (p_fecha_desde IS NULL OR d.fecha >= p_fecha_desde)
      AND (p_fecha_hasta IS NULL OR d.fecha <= p_fecha_hasta)
      AND (p_id_cliente IS NULL OR d.id_cliente = p_id_cliente);

    RETURN json_build_object('total', v_total, 'cantidad', v_cantidad);
END;
$function$;


-- ==== funciones/dashboard/dash_ventas_netas.sql ====
-- Dashboard: suma de ventas de ciertos tipos de comprobante en un rango
DROP FUNCTION IF EXISTS public.dash_ventas_netas (
  p_fecha_desde date,
  p_fecha_hasta date,
  p_id_cliente integer
);

CREATE OR REPLACE FUNCTION public.dash_ventas_netas (
  p_fecha_desde date DEFAULT NULL::date,
  p_fecha_hasta date DEFAULT NULL::date,
  p_id_cliente integer DEFAULT NULL::integer
) RETURNS numeric LANGUAGE plpgsql AS $function$
DECLARE
    v_total NUMERIC(14,2);
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT COALESCE(SUM(total_importe), 0)
    INTO v_total
    FROM ven_comprobante vc
    WHERE vc.estado = 1
      AND EXISTS (
              SELECT 1
              FROM gen_lista_opciones tipo
              JOIN gen_lista lista ON lista.id = tipo.id_lista AND lista.nombre = 'TipoComprobante'
              JOIN gen_lista_opciones interno ON interno.id = vc.id_estado
              JOIN gen_lista lista_interno ON lista_interno.id = interno.id_lista AND lista_interno.nombre = 'EstadoDocumento'
              JOIN gen_lista_opciones sunat ON sunat.id = vc.id_estado_sunat
              JOIN gen_lista lista_sunat ON lista_sunat.id = sunat.id_lista AND lista_sunat.nombre = 'EstadoSunat'
              WHERE tipo.id = vc.id_tipo_comprobante
                AND interno.nombre IN ('PENDIENTE', 'PAGADO')
                AND (
                    (tipo.descripcion IN ('01', '03') AND sunat.nombre = 'ACEPTADO')
                    OR (tipo.descripcion = 'VSD' AND sunat.nombre = 'NO_APLICA')
                )
          )
      AND (p_fecha_desde IS NULL OR fecha >= p_fecha_desde)
      AND (p_fecha_hasta IS NULL OR fecha <= p_fecha_hasta)
      AND (p_id_cliente IS NULL OR id_cliente = p_id_cliente);

    -- Las devoluciones vigentes del rango se restan del ingreso (por fecha de la devolución).
    v_total := v_total - COALESCE((
        dash_devoluciones(p_fecha_desde, p_fecha_hasta, p_id_cliente)->>'total'
    )::NUMERIC, 0);

    RETURN v_total;
END;
$function$;


-- ==== funciones/ventas/ven_obtener_comprobante.sql ====
-- Obtiene comprobante por id
DROP FUNCTION IF EXISTS public.ven_obtener_comprobante (p_id integer);

CREATE OR REPLACE FUNCTION public.ven_obtener_comprobante (p_id integer) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_registro JSON;
    v_detalles JSON;
    v_cuotas JSON;
    v_pagos JSON;
    v_prestamos JSON;
    v_garantias JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    SELECT row_to_json(t) INTO v_registro
    FROM (
        SELECT
            c.id,
            c.xmin::text AS version,
            ven_comprobante_permite_edicion(c) AS permite_edicion_segura,
            EXISTS(SELECT 1 FROM ven_vsd_operacion o WHERE o.id_comprobante=c.id AND o.tipo='CAMBIO_BALON' AND o.datos->>'tipoOperacion'='CAMBIO') AS tiene_cambio_fisico,
            c.id_tipo_comprobante,
            tc.nombre AS nombre_tipo_comprobante,
            tc.descripcion AS codigo_tipo_comprobante,
            c.serie,
            c.numero,
            c.id_estado_sunat,
            es.nombre AS nombre_estado_sunat,
            c.id_tipo_operacion_sunat,
            tos.nombre AS nombre_tipo_operacion_sunat,
            tos.descripcion AS codigo_tipo_operacion_sunat,
            c.id_comprobante_origen,
            co.serie AS serie_comprobante_origen,
            co.numero AS numero_comprobante_origen,
            tc_origen.descripcion AS codigo_tipo_comprobante_origen,
            tc_origen.nombre AS nombre_tipo_comprobante_origen,
            c.id_motivo_nota,
            mn.nombre AS nombre_motivo_nota,
            mn.descripcion AS codigo_motivo_nota,
            c.ticket_sunat,
            c.hash_documento,
            c.xml_firmado,
            c.cdr_respuesta,
            c.id_tipo_movimiento,
            tm.nombre AS nombre_tipo_movimiento,
            c.id_tipo_venta,
            tv.nombre AS nombre_tipo_venta,
            c.fecha,
            c.fecha_venta,
            COALESCE(c.fecha_venta, c.fecha) AS fecha_caja,
            c.fecha_vencimiento,
            c.tipo_cambio,
            c.id_cliente,
            COALESCE(
                cl.razon_social,
                TRIM(CONCAT_WS(' ', cl.nombres, cl.apellido_paterno, cl.apellido_materno))
            ) AS nombre_cliente,
            cl.numero_documento AS documento_cliente,
            c.id_sucursal,
            su.nombre AS nombre_sucursal,
            c.id_almacen,
            al.nombre AS nombre_almacen,
            c.id_condicion_pago,
            cp.nombre AS nombre_condicion_pago,
            COALESCE(cp.dias_credito, 0) AS dias_credito,
            COALESCE(cp.numero_cuotas, 0) AS numero_cuotas,
            c.id_moneda,
            mo.nombre AS nombre_moneda,
            mo.descripcion AS codigo_moneda,
            c.id_medio_pago,
            mp.nombre AS nombre_medio_pago,
            c.sub_total,
            c.descuento,
            c.valor_venta,
            c.igv,
            c.total_importe,
            c.anticipos,
            c.exonerado,
            c.glosa,
            c.observaciones,
            c.periodo_contable,
            c.operacion,
            c.origen_pos,
            c.id_estado,
            ed.nombre AS nombre_estado,
            c.estado,
            c.fecha_creacion,
            c.fecha_modificacion,
            c.id_usuario_creacion,
            uc.nombre AS nombre_usuario_creacion,
            c.id_usuario_modificacion,
            um.nombre AS nombre_usuario_modificacion,
            act.id AS id_actividad,
            act.titulo AS titulo_actividad,
            act.nombre_tipo_actividad,
            act.nombre_estado_actividad,
            act.nombre_chofer_responsable,
            (act.id IS NOT NULL) AS tiene_actividad,
            docsal.id AS id_doc_salida,
            docsal.numero AS numero_doc_salida
        FROM ven_comprobante c
        LEFT JOIN gen_lista_opciones tc ON c.id_tipo_comprobante = tc.id
        LEFT JOIN gen_lista_opciones es ON c.id_estado_sunat = es.id
        LEFT JOIN gen_lista_opciones tos ON c.id_tipo_operacion_sunat = tos.id
        LEFT JOIN ven_comprobante co ON c.id_comprobante_origen = co.id
        LEFT JOIN gen_lista_opciones tc_origen ON co.id_tipo_comprobante = tc_origen.id
        LEFT JOIN gen_lista_opciones mn ON c.id_motivo_nota = mn.id
        LEFT JOIN gen_lista_opciones tm ON c.id_tipo_movimiento = tm.id
        LEFT JOIN gen_lista_opciones tv ON c.id_tipo_venta = tv.id
        LEFT JOIN cli_clientes cl ON c.id_cliente = cl.id
        LEFT JOIN gen_sucursal su ON c.id_sucursal = su.id
        LEFT JOIN gen_almacen al ON c.id_almacen = al.id
        LEFT JOIN gen_condicion_pago cp ON c.id_condicion_pago = cp.id
        LEFT JOIN gen_lista_opciones mo ON c.id_moneda = mo.id
        LEFT JOIN gen_lista_opciones mp ON c.id_medio_pago = mp.id
        LEFT JOIN gen_lista_opciones ed ON c.id_estado = ed.id
        LEFT JOIN auth_usuarios uc ON c.id_usuario_creacion = uc.id
        LEFT JOIN auth_usuarios um ON c.id_usuario_modificacion = um.id
        LEFT JOIN LATERAL (
            SELECT
                a.id,
                a.titulo,
                ta.nombre AS nombre_tipo_actividad,
                ea.nombre AS nombre_estado_actividad,
                TRIM(CONCAT_WS(' ', ch.nombres, ch.apellido_paterno, ch.apellido_materno)) AS nombre_chofer_responsable
            FROM age_actividad a
            LEFT JOIN gen_lista_opciones ta ON ta.id = a.id_tipo_actividad
            LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
            LEFT JOIN gen_chofer ch ON ch.id = a.id_chofer_responsable
            WHERE (
                    a.id_comprobante = c.id
                    OR a.id_doc_salida IN (
                        SELECT ds.id
                        FROM doc_salida ds
                        WHERE ds.id_venta = c.id AND ds.estado = 1
                    )
                  )
              AND a.estado = 1
              AND COALESCE(UPPER(TRIM(ea.nombre)), '') NOT IN ('CANCELADA', 'CANCELADO')
            ORDER BY a.id DESC
            LIMIT 1
        ) act ON TRUE
        LEFT JOIN LATERAL (
            SELECT d.id, d.numero
            FROM doc_salida d
            JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
            WHERE d.id_venta = c.id
              AND d.estado = 1
              AND ec.nombre <> 'ANULADA'
            ORDER BY d.id DESC
            LIMIT 1
        ) docsal ON TRUE
        WHERE c.id = p_id AND c.estado = 1
    ) t;

    IF v_registro IS NULL THEN
        RETURN json_build_object('registro', NULL);
    END IF;

    SELECT COALESCE(json_agg(row_to_json(d) ORDER BY d.item), '[]'::JSON) INTO v_detalles
    FROM (
        SELECT
            d.id,
            d.id_comprobante,
            d.item,
            d.id_producto,
            p.codigo AS codigo_producto,
            p.nombre AS nombre_producto,
            p.es_gas,
            p.es_servicio,
            p.es_alquilable,
            d.descripcion,
            d.id_unidad_medida,
            um.nombre AS nombre_unidad_medida,
            d.cantidad,
            COALESCE((
                SELECT SUM(nd.cantidad)
                FROM ven_comprobante nc
                INNER JOIN gen_lista_opciones tc
                    ON tc.id = nc.id_tipo_comprobante
                   AND tc.descripcion = '07'
                INNER JOIN ven_comprobante_detalle nd
                    ON nd.id_comprobante = nc.id
                   AND nd.estado = 1
                   AND nd.id_producto = d.id_producto
                LEFT JOIN gen_lista_opciones es ON es.id = nc.id_estado_sunat
                WHERE nc.id_comprobante_origen = p_id
                  AND nc.estado = 1
                  AND COALESCE(es.nombre, '') NOT IN ('BAJA')
            ), 0) AS cantidad_nc_previa,
            ven_cantidad_devuelta_producto(p_id, d.id_producto) AS cantidad_devuelta_previa,
            GREATEST(
                d.cantidad - COALESCE((
                    SELECT SUM(nd.cantidad)
                    FROM ven_comprobante nc
                    INNER JOIN gen_lista_opciones tc
                        ON tc.id = nc.id_tipo_comprobante
                       AND tc.descripcion = '07'
                    INNER JOIN ven_comprobante_detalle nd
                        ON nd.id_comprobante = nc.id
                       AND nd.estado = 1
                       AND nd.id_producto = d.id_producto
                    LEFT JOIN gen_lista_opciones es ON es.id = nc.id_estado_sunat
                    WHERE nc.id_comprobante_origen = p_id
                      AND nc.estado = 1
                      AND COALESCE(es.nombre, '') NOT IN ('BAJA')
                ), 0)
                - ven_cantidad_devuelta_producto(p_id, d.id_producto),
                0
            ) AS cantidad_disponible_nc,
            d.precio_unitario,
            d.descuento,
            d.valor_venta,
            d.porcentaje_igv,
            d.id_afectacion_igv,
            ai.nombre AS nombre_afectacion_igv,
            ai.descripcion AS codigo_afectacion_igv,
            d.impuesto,
            d.importe,
            d.id_balon,
            b.codigo_balon,
            d.capacidad_cilindro,
            d.id_estado_cilindro,
            ec.nombre AS nombre_estado_cilindro,
            (COALESCE(d.descripcion, '') ~* 'garant[ií]a') AS es_linea_garantia,
            d.estado,
            d.fecha_creacion,
            d.fecha_modificacion
        FROM ven_comprobante_detalle d
        LEFT JOIN pro_producto p ON d.id_producto = p.id
        LEFT JOIN gen_lista_opciones um ON d.id_unidad_medida = um.id
        LEFT JOIN gen_lista_opciones ai ON d.id_afectacion_igv = ai.id
        LEFT JOIN bal_balon b ON d.id_balon = b.id
        LEFT JOIN gen_lista_opciones ec ON d.id_estado_cilindro = ec.id
        WHERE d.id_comprobante = p_id AND d.estado = 1
    ) d;

    SELECT COALESCE(json_agg(row_to_json(q) ORDER BY q.numero_cuota), '[]'::JSON) INTO v_cuotas
    FROM (
        SELECT
            q.id,
            q.id_comprobante,
            q.numero_cuota,
            q.fecha_vencimiento,
            q.monto,
            q.monto_pagado,
            q.id_estado,
            eq.nombre AS nombre_estado,
            q.estado,
            q.fecha_creacion,
            q.fecha_modificacion
        FROM ven_cuotas q
        LEFT JOIN gen_lista_opciones eq ON q.id_estado = eq.id
        WHERE q.id_comprobante = p_id AND q.estado = 1
    ) q;

    SELECT COALESCE(json_agg(row_to_json(pg) ORDER BY pg.item), '[]'::JSON) INTO v_pagos
    FROM (
        SELECT
            pp.id,
            pp.item,
            pp.id_medio_pago,
            mp.nombre AS nombre_medio_pago,
            pp.id_cuenta_bancaria,
            COALESCE(cb.alias, cb.titular, cb.numero_cuenta) AS cuenta_bancaria,
            pp.monto,
            pp.numero_operacion,
            pp.referencia,
            pp.observacion
        FROM ven_comprobante_pago pp
        LEFT JOIN gen_lista_opciones mp ON mp.id = pp.id_medio_pago
        LEFT JOIN gen_cuenta_bancaria cb ON cb.id = pp.id_cuenta_bancaria
        WHERE pp.id_comprobante = p_id AND pp.estado = 1
    ) pg;

    SELECT COALESCE(json_agg(row_to_json(pr) ORDER BY pr.id), '[]'::JSON) INTO v_prestamos
    FROM (
        SELECT
            p.id,
            p.numero_prestamo,
            p.id_tipo_prestamo,
            tp.nombre AS nombre_tipo_prestamo,
            p.id_almacen,
            a.nombre AS nombre_almacen,
            p.fecha_salida,
            p.fecha_retorno_pactada,
            p.fecha_retorno_real,
            p.titulo,
            p.observacion,
            p.id_estado,
            ep.nombre AS nombre_estado,
            p.id_prestamo_origen,
            po.numero_prestamo AS numero_prestamo_origen,
            (
                SELECT COALESCE(json_agg(row_to_json(bl) ORDER BY bl.rol, bl.id), '[]'::JSON)
                FROM (
                    SELECT
                        pd.id,
                        pd.rol,
                        pd.id_balon,
                        b.codigo_balon,
                        b.numero_serie,
                        b.id_tipo_balon,
                        tb.nombre AS nombre_tipo_balon,
                        tb.capacidad,
                        b.id_estado_balon,
                        eb.nombre AS nombre_estado_balon,
                        pd.id_producto,
                        COALESCE(pgas.nombre, prod.nombre) AS nombre_producto,
                        pd.fecha_entregado,
                        pd.fecha_prestamo,
                        pd.fecha_vencimiento,
                        pd.fecha_devolucion,
                        pd.id_estado,
                        epd.nombre AS nombre_estado,
                        pd.motivo_especifico,
                        pd.observacion
                    FROM bal_prestamo_detalle pd
                    LEFT JOIN bal_balon b ON b.id = pd.id_balon
                    LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon
                    LEFT JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
                    LEFT JOIN pro_producto prod ON prod.id = pd.id_producto
                    LEFT JOIN pro_producto pgas ON pgas.id = b.id_producto_gas
                    LEFT JOIN gen_lista_opciones epd ON epd.id = pd.id_estado
                    WHERE pd.id_prestamo = p.id AND pd.estado = 1
                ) bl
            ) AS balones
        FROM bal_prestamo p
        LEFT JOIN gen_lista_opciones tp ON tp.id = p.id_tipo_prestamo
        LEFT JOIN gen_almacen a ON a.id = p.id_almacen
        LEFT JOIN gen_lista_opciones ep ON ep.id = p.id_estado
        LEFT JOIN bal_prestamo po ON po.id = p.id_prestamo_origen
        WHERE p.id_comprobante_venta = p_id AND p.estado = 1
    ) pr;

    SELECT COALESCE(json_agg(row_to_json(gr) ORDER BY gr.id), '[]'::JSON) INTO v_garantias
    FROM (
        SELECT
            g.id,
            g.id_cliente,
            g.id_prestamo,
            pr.numero_prestamo,
            g.id_alquiler,
            alq.numero_alquiler,
            g.id_producto,
            prod.nombre AS nombre_producto,
            g.cantidad_venta,
            g.id_unidad_medida,
            umg.nombre AS nombre_unidad_medida,
            g.ubicacion,
            g.fecha_registro,
            g.monto_cobrado,
            g.monto_devuelto,
            g.monto_saldo,
            g.id_estado,
            eg.nombre AS nombre_estado,
            g.id_medio_pago,
            mpg.nombre AS nombre_medio_pago,
            g.observacion,
            COALESCE((
                SELECT SUM(gm.monto)
                FROM ven_garantia_movimiento gm
                INNER JOIN gen_lista_opciones tmg ON tmg.id = gm.id_tipo_movimiento
                WHERE gm.id_garantia = g.id
                  AND gm.id_comprobante = p_id
                  AND gm.estado = 1
                  AND UPPER(tmg.nombre) = 'COBRO'
            ), 0) AS monto_cobrado_comprobante
        FROM ven_garantia g
        LEFT JOIN bal_prestamo pr ON pr.id = g.id_prestamo
        LEFT JOIN bal_alquiler alq ON alq.id = g.id_alquiler
        LEFT JOIN pro_producto prod ON prod.id = g.id_producto
        LEFT JOIN gen_lista_opciones umg ON umg.id = g.id_unidad_medida
        LEFT JOIN gen_lista_opciones eg ON eg.id = g.id_estado
        LEFT JOIN gen_lista_opciones mpg ON mpg.id = g.id_medio_pago
        WHERE g.estado = 1
          AND (
              pr.id_comprobante_venta = p_id
              OR alq.id_comprobante_venta = p_id
              OR EXISTS (
                  SELECT 1
                  FROM ven_garantia_movimiento gm
                  WHERE gm.id_garantia = g.id
                    AND gm.id_comprobante = p_id
                    AND gm.estado = 1
              )
          )
    ) gr;

    RETURN json_build_object(
        'registro', v_registro,
        'detalles', v_detalles,
        'cuotas', v_cuotas,
        'pagos', v_pagos,
        'prestamos', v_prestamos,
        'garantias', v_garantias
    );
END;
$function$;


-- ==== funciones/ventas/ven_crear_comprobante.sql ====
-- Emite un comprobante de venta con detalles, cuotas y pagos, y aplica sus efectos (fecha de venta opcional para la caja)
DROP FUNCTION IF EXISTS public.ven_crear_comprobante (
  p_id_tipo_comprobante integer,
  p_serie character varying,
  p_numero character varying,
  p_fecha date,
  p_id_cliente integer,
  p_detalles json,
  p_id_tipo_operacion_sunat integer,
  p_id_comprobante_origen integer,
  p_id_motivo_nota integer,
  p_id_tipo_movimiento integer,
  p_id_tipo_venta integer,
  p_fecha_vencimiento date,
  p_tipo_cambio numeric,
  p_id_sucursal integer,
  p_id_almacen integer,
  p_id_condicion_pago integer,
  p_id_moneda integer,
  p_id_medio_pago integer,
  p_glosa character varying,
  p_observaciones character varying,
  p_periodo_contable character varying,
  p_operacion character varying,
  p_id_estado integer,
  p_cuotas json,
  p_id_usuario_auditoria integer,
  p_origen_pos character varying,
  p_efectos_pos json,
  p_pagos json
);

DROP FUNCTION IF EXISTS public.ven_crear_comprobante (
  p_id_tipo_comprobante integer,
  p_serie character varying,
  p_numero character varying,
  p_fecha date,
  p_id_cliente integer,
  p_detalles json,
  p_id_tipo_operacion_sunat integer,
  p_id_comprobante_origen integer,
  p_id_motivo_nota integer,
  p_id_tipo_movimiento integer,
  p_id_tipo_venta integer,
  p_fecha_vencimiento date,
  p_tipo_cambio numeric,
  p_id_sucursal integer,
  p_id_almacen integer,
  p_id_condicion_pago integer,
  p_id_moneda integer,
  p_id_medio_pago integer,
  p_glosa character varying,
  p_observaciones character varying,
  p_periodo_contable character varying,
  p_operacion character varying,
  p_id_estado integer,
  p_cuotas json,
  p_id_usuario_auditoria integer,
  p_origen_pos character varying,
  p_efectos_pos json,
  p_pagos json,
  p_fecha_venta date
);

CREATE OR REPLACE FUNCTION public.ven_crear_comprobante (
  p_id_tipo_comprobante integer,
  p_serie character varying,
  p_numero character varying DEFAULT NULL::character varying,
  p_fecha date DEFAULT NULL::date,
  p_id_cliente integer DEFAULT NULL::integer,
  p_detalles json DEFAULT '[]'::json,
  p_id_tipo_operacion_sunat integer DEFAULT NULL::integer,
  p_id_comprobante_origen integer DEFAULT NULL::integer,
  p_id_motivo_nota integer DEFAULT NULL::integer,
  p_id_tipo_movimiento integer DEFAULT NULL::integer,
  p_id_tipo_venta integer DEFAULT NULL::integer,
  p_fecha_vencimiento date DEFAULT NULL::date,
  p_tipo_cambio numeric DEFAULT 3.5,
  p_id_sucursal integer DEFAULT NULL::integer,
  p_id_almacen integer DEFAULT NULL::integer,
  p_id_condicion_pago integer DEFAULT NULL::integer,
  p_id_moneda integer DEFAULT NULL::integer,
  p_id_medio_pago integer DEFAULT NULL::integer,
  p_glosa character varying DEFAULT NULL::character varying,
  p_observaciones character varying DEFAULT NULL::character varying,
  p_periodo_contable character varying DEFAULT NULL::character varying,
  p_operacion character varying DEFAULT NULL::character varying,
  p_id_estado integer DEFAULT NULL::integer,
  p_cuotas json DEFAULT NULL::json,
  p_id_usuario_auditoria integer DEFAULT NULL::integer,
  p_origen_pos character varying DEFAULT NULL::character varying,
  p_efectos_pos json DEFAULT NULL::json,
  p_pagos json DEFAULT NULL::json,
  p_fecha_venta date DEFAULT NULL::date
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_err_pagos TEXT;
    -- Fecha en que se hizo la venta: manda en la caja y el libro diario. p_fecha es la emisión (SUNAT, correlativo).
    v_fecha_venta DATE;
    v_mueve_efectivo BOOLEAN;
    -- Factura/boleta emitida desde una venta sin documento (NV/VSD): esa venta ya pasó por su caja.
    v_desde_vsd BOOLEAN := FALSE;
    v_fecha_venta_origen DATE;
    v_id INTEGER;
    v_id_detalle INTEGER;
    v_serie VARCHAR;
    v_numero VARCHAR;
    v_detalle JSON;
    v_cuota JSON;
    v_item INTEGER;
    v_items_sin_kardex INTEGER[];
    v_id_producto INTEGER;
    v_cantidad NUMERIC(12,4);
    v_precio_unitario NUMERIC(12,6);
    v_descuento_linea NUMERIC(12,4);
    v_porcentaje_igv NUMERIC(6,4);
    v_valor_linea NUMERIC(12,4);
    v_impuesto_linea NUMERIC(12,4);
    v_importe_linea NUMERIC(12,4);
    v_codigo_afectacion VARCHAR;
    v_sub_total NUMERIC(12,4) := 0;
    v_descuento_total NUMERIC(12,4) := 0;
    v_valor_venta_total NUMERIC(12,4) := 0;
    v_igv_total NUMERIC(12,4) := 0;
    v_total_importe NUMERIC(12,4) := 0;
    v_exonerado_total NUMERIC(12,4) := 0;
    v_id_estado_sunat INTEGER;
    v_id_estado_doc INTEGER;
    v_codigo_tipo VARCHAR;
    v_numero_cuota INTEGER;
    v_id_estado_cuota INTEGER;
    v_serie_origen VARCHAR;
    v_familia_origen CHAR(1);
    v_afecta_stock BOOLEAN;
    v_requiere_stock BOOLEAN := FALSE;
    v_es_conversion_vsd BOOLEAN := FALSE;
    v_es_nota_credito BOOLEAN := FALSE;
    v_codigo_tipo_origen VARCHAR;
    v_id_almacen_origen INTEGER;
    v_id_tipo_mov_inv INTEGER;
    v_id_tipo_mov_ingreso INTEGER;
    v_nombre_tipo_venta VARCHAR;
    v_stock_disponible NUMERIC(12,4);
    v_mov_result JSON;
    v_glosa_mov VARCHAR;
    v_qty_origen NUMERIC(12,4);
    v_qty_nc_previas NUMERIC(12,4);
    v_qty_nueva NUMERIC(12,4);
    v_delta_stock NUMERIC(12,4);
    v_estado_sunat_origen VARCHAR;
    v_id_afectacion_igv INTEGER;
    v_nombre_unidad VARCHAR;
    v_es_gas BOOLEAN;
    v_es_servicio BOOLEAN;
    v_err_caja TEXT;
    v_dias_credito INTEGER := 0;
    v_numero_cuotas INTEGER := 0;
    v_dia_mes_pago INTEGER;
    v_fecha_venc_cxc DATE;
    v_fecha_primera_cuota DATE;
    v_id_tipo_cobrar INTEGER;
    v_cxc_result JSON;
    v_mes_base DATE;
    v_ultimo_dia_mes DATE;
    v_total_origen NUMERIC(12,4);
    v_id_balon INTEGER;
    v_nombre_estado_balon VARCHAR;
    v_id_estado_pendiente_envio INTEGER;
    v_id_estado_disponible INTEGER;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_id_comprobante_origen IS NOT NULL THEN
        PERFORM 1 FROM ven_comprobante WHERE id=p_id_comprobante_origen FOR UPDATE;
    END IF;

    IF p_id_comprobante_origen IS NOT NULL AND EXISTS (
        SELECT 1 FROM ven_vsd_operacion WHERE id_comprobante=p_id_comprobante_origen AND tipo='CAMBIO_BALON' AND datos->>'tipoOperacion'='CAMBIO'
    ) THEN
        RAISE EXCEPTION 'La venta tiene cambios físicos registrados. Debe conciliarse antes de generar un documento derivado';
    END IF;

    v_serie := UPPER(TRIM(p_serie));

    IF p_id_tipo_comprobante IS NULL THEN
        RETURN json_build_object('error', 'El tipo de comprobante es obligatorio', 'registro', NULL);
    END IF;

    IF v_serie IS NULL OR v_serie = '' THEN
        RETURN json_build_object('error', 'La serie es obligatoria', 'registro', NULL);
    END IF;

    IF p_fecha IS NULL THEN
        RETURN json_build_object('error', 'La fecha del comprobante es obligatoria', 'registro', NULL);
    END IF;

    IF p_id_sucursal IS NULL AND p_id_almacen IS NOT NULL THEN
        SELECT a.id_sucursal INTO p_id_sucursal
        FROM gen_almacen a
        WHERE a.id = p_id_almacen
          AND a.estado = 1
        LIMIT 1;
    END IF;

    IF p_id_comprobante_origen IS NOT NULL THEN
        SELECT
            UPPER(COALESCE(tori.descripcion, '')) IN ('NV', 'VSD')
                AND COALESCE(tnue.descripcion, '') IN ('01', '03'),
            COALESCE(ori.fecha_venta, ori.fecha)
        INTO v_desde_vsd, v_fecha_venta_origen
        FROM ven_comprobante ori
        JOIN gen_lista_opciones tori ON tori.id = ori.id_tipo_comprobante
        LEFT JOIN gen_lista_opciones tnue ON tnue.id = p_id_tipo_comprobante
        WHERE ori.id = p_id_comprobante_origen;
        v_desde_vsd := COALESCE(v_desde_vsd, FALSE);
    END IF;

    -- Desde una venta sin documento la fecha de venta es la de esa venta (se emite con la fecha de hoy).
    v_fecha_venta := COALESCE(
        p_fecha_venta,
        CASE WHEN v_desde_vsd THEN LEAST(v_fecha_venta_origen, p_fecha) END,
        p_fecha
    );

    IF v_fecha_venta > p_fecha THEN
        RETURN json_build_object(
            'error', format(
                'La fecha de venta (%s) no puede ser posterior a la fecha de emisión (%s)',
                to_char(v_fecha_venta, 'DD/MM/YYYY'), to_char(p_fecha, 'DD/MM/YYYY')
            ),
            'registro', NULL
        );
    END IF;

    -- Solo el efectivo exige la caja abierta del día de la venta; transferencia, Yape, Plin, tarjeta
    -- o crédito se pueden registrar en un día con la caja cerrada (su arqueo se recalcula al final).
    -- Desde una venta sin documento no se pide caja: el cobro ya entró con esa venta y la caja
    -- no vuelve a contar el documento derivado (fin_caja_calcular_totales).
    v_mueve_efectivo := NOT v_desde_vsd
        AND ven_pagos_mueven_efectivo(p_pagos, p_id_medio_pago, p_id_condicion_pago);
    IF v_mueve_efectivo THEN
        v_err_caja := fin_caja_assert_abierta(v_fecha_venta, p_id_sucursal);
        IF v_err_caja IS NOT NULL THEN
            IF v_fecha_venta <> p_fecha THEN
                v_err_caja := 'La venta del ' || to_char(v_fecha_venta, 'DD/MM/YYYY')
                    || ' se cobra en efectivo. ' || v_err_caja;
            END IF;
            RETURN json_build_object('error', v_err_caja, 'registro', NULL);
        END IF;
    END IF;

    IF p_id_cliente IS NULL THEN
        RETURN json_build_object('error', 'El cliente es obligatorio', 'registro', NULL);
    END IF;

    IF p_detalles IS NULL OR json_typeof(p_detalles) <> 'array' OR json_array_length(p_detalles) = 0 THEN
        RETURN json_build_object('error', 'Debe registrar al menos un detalle', 'registro', NULL);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM gen_lista_opciones WHERE id = p_id_tipo_comprobante AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'El tipo de comprobante indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM cli_clientes WHERE id = p_id_cliente AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'El cliente indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    SELECT lo.descripcion INTO v_codigo_tipo
    FROM gen_lista_opciones lo
    WHERE lo.id = p_id_tipo_comprobante;

    IF v_codigo_tipo IN ('NV', 'VSD') THEN
        IF NOT (
            (char_length(v_serie) = 5 AND left(v_serie, 3) = 'VSD')
            OR (char_length(v_serie) = 4 AND left(v_serie, 2) = 'NV')
        ) THEN
            RETURN json_build_object(
                'error',
                'La venta sin documento debe usar serie VSD## (ej. VSD01)',
                'registro',
                NULL
            );
        END IF;
    ELSIF char_length(v_serie) <> 4 THEN
        RETURN json_build_object(
            'error',
            'La serie electrónica debe tener 4 caracteres (ej. F001, B001, FC01)',
            'registro',
            NULL
        );
    END IF;

    IF v_codigo_tipo = '01' AND left(v_serie, 1) <> 'F' THEN
        RETURN json_build_object('error', 'La factura debe usar serie que inicie con F (ej. F001)', 'registro', NULL);
    END IF;

    IF v_codigo_tipo = '03' AND left(v_serie, 1) <> 'B' THEN
        RETURN json_build_object('error', 'La boleta debe usar serie que inicie con B (ej. B001)', 'registro', NULL);
    END IF;

    IF v_codigo_tipo IN ('07', '08') AND left(v_serie, 1) NOT IN ('F', 'B') THEN
        RETURN json_build_object(
            'error',
            'La nota de crédito/débito debe usar serie que inicie con F o B según el comprobante origen (ej. FC01 / BC01)',
            'registro',
            NULL
        );
    END IF;

    IF v_codigo_tipo IN ('07', '08') AND p_id_comprobante_origen IS NULL THEN
        RETURN json_build_object('error', 'La nota de crédito/débito requiere el comprobante de origen', 'registro', NULL);
    END IF;

    IF p_id_comprobante_origen IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM ven_comprobante WHERE id = p_id_comprobante_origen AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'El comprobante de origen no existe o está inactivo', 'registro', NULL);
    END IF;

    IF v_codigo_tipo IN ('07', '08') AND p_id_comprobante_origen IS NOT NULL THEN
        SELECT es.nombre
        INTO v_estado_sunat_origen
        FROM ven_comprobante c
        LEFT JOIN gen_lista_opciones es ON es.id = c.id_estado_sunat
        WHERE c.id = p_id_comprobante_origen
          AND c.estado = 1;

        IF COALESCE(v_estado_sunat_origen, '') <> 'ACEPTADO' THEN
            RETURN json_build_object(
                'error',
                'Solo se puede crear nota de crédito/débito sobre un comprobante ACEPTADO por SUNAT',
                'registro',
                NULL
            );
        END IF;
    END IF;

    v_es_nota_credito := (v_codigo_tipo = '07');

    IF p_id_comprobante_origen IS NOT NULL AND v_codigo_tipo IN ('01', '03') THEN
        SELECT lo.descripcion, c.id_almacen
        INTO v_codigo_tipo_origen, v_id_almacen_origen
        FROM ven_comprobante c
        INNER JOIN gen_lista_opciones lo ON c.id_tipo_comprobante = lo.id
        WHERE c.id = p_id_comprobante_origen AND c.estado = 1;

        IF v_codigo_tipo_origen IN ('NV', 'VSD') THEN
            v_es_conversion_vsd := TRUE;

            IF EXISTS (
                SELECT 1
                FROM ven_comprobante
                WHERE id_comprobante_origen = p_id_comprobante_origen
                  AND estado = 1
            ) THEN
                RETURN json_build_object(
                    'error',
                    'Esta venta sin documento ya fue convertida a boleta/factura',
                    'registro',
                    NULL
                );
            END IF;

            -- [devoluciones] La boleta saldría por la venta completa: primero se anulan las devoluciones.
            IF ven_devoluciones_vigentes(p_id_comprobante_origen) IS NOT NULL THEN
                RETURN json_build_object('error',
                    format('La venta sin documento tiene devoluciones vigentes (%s): anúlalas antes de convertirla', ven_devoluciones_vigentes(p_id_comprobante_origen)),
                    'registro', NULL);
            END IF;
            -- [/devoluciones]

            IF p_id_condicion_pago IS NULL OR p_fecha_vencimiento IS NULL THEN
                SELECT
                    COALESCE(p_id_condicion_pago, c.id_condicion_pago),
                    COALESCE(p_fecha_vencimiento, c.fecha_vencimiento)
                INTO p_id_condicion_pago, p_fecha_vencimiento
                FROM ven_comprobante c
                WHERE c.id = p_id_comprobante_origen
                  AND c.estado = 1;
            END IF;

            IF p_id_almacen IS NULL THEN
                p_id_almacen := v_id_almacen_origen;
            ELSIF v_id_almacen_origen IS NOT NULL AND p_id_almacen <> v_id_almacen_origen THEN
                RETURN json_build_object(
                    'error',
                    'Al convertir, el almacén debe ser el mismo de la venta sin documento',
                    'registro',
                    NULL
                );
            END IF;
        END IF;
    END IF;

    IF v_codigo_tipo IN ('07', '08') AND p_id_comprobante_origen IS NOT NULL THEN
        SELECT UPPER(TRIM(serie)) INTO v_serie_origen
        FROM ven_comprobante
        WHERE id = p_id_comprobante_origen AND estado = 1;

        v_familia_origen := left(COALESCE(v_serie_origen, ''), 1);
        IF v_familia_origen IN ('F', 'B') AND left(v_serie, 1) <> v_familia_origen THEN
            RETURN json_build_object(
                'error',
                format(
                    'La serie de la nota debe iniciar con %s igual que el comprobante origen (%s)',
                    v_familia_origen,
                    v_serie_origen
                ),
                'registro',
                NULL
            );
        END IF;
    END IF;

    SELECT (ven_obtener_siguiente_numero(p_id_tipo_comprobante, v_serie)->>'numero')
    INTO v_numero;

    IF v_numero IS NULL OR TRIM(v_numero) = '' THEN
        RETURN json_build_object('error', 'No se pudo asignar el correlativo del comprobante', 'registro', NULL);
    END IF;

    IF EXISTS (
        SELECT 1 FROM ven_comprobante
        WHERE UPPER(TRIM(serie)) = v_serie AND numero = v_numero
    ) THEN
        RETURN json_build_object(
            'error', 'Ya existe un comprobante con la serie ' || v_serie || ' y número ' || v_numero,
            'registro', NULL
        );
    END IF;

    SELECT lo.id INTO v_id_estado_sunat
    FROM gen_lista_opciones lo
    INNER JOIN gen_lista l ON lo.id_lista = l.id
    WHERE l.nombre = 'EstadoSunat'
      AND lo.nombre = CASE
        WHEN v_codigo_tipo IN ('NV', 'VSD') THEN 'NO_APLICA'
        ELSE 'PENDIENTE'
      END
      AND lo.estado = 1
    LIMIT 1;

    IF p_id_estado IS NOT NULL THEN
        v_id_estado_doc := p_id_estado;
    ELSE
        SELECT lo.id INTO v_id_estado_doc
        FROM gen_lista_opciones lo
        INNER JOIN gen_lista l ON lo.id_lista = l.id
        WHERE l.nombre = 'EstadoDocumento' AND lo.nombre = 'PENDIENTE' AND lo.estado = 1
        LIMIT 1;
    END IF;

    SELECT lo.id INTO v_id_estado_cuota
    FROM gen_lista_opciones lo
    INNER JOIN gen_lista l ON lo.id_lista = l.id
    WHERE l.nombre = 'EstadoCuota' AND lo.nombre = 'PENDIENTE' AND lo.estado = 1
    LIMIT 1;

    FOR v_detalle IN SELECT value FROM json_array_elements(p_detalles)
    LOOP
        v_id_producto := NULLIF((v_detalle->>'id_producto')::INTEGER, 0);
        v_cantidad := COALESCE((v_detalle->>'cantidad')::NUMERIC, 0);
        v_precio_unitario := COALESCE((v_detalle->>'precio_unitario')::NUMERIC, 0);
        v_descuento_linea := COALESCE((v_detalle->>'descuento')::NUMERIC, 0);
        v_porcentaje_igv := COALESCE((v_detalle->>'porcentaje_igv')::NUMERIC, 18);

        IF v_id_producto IS NULL THEN
            RETURN json_build_object('error', 'Cada detalle debe indicar id_producto', 'registro', NULL);
        END IF;

        IF v_cantidad <= 0 THEN
            RETURN json_build_object('error', 'La cantidad de cada detalle debe ser mayor a cero', 'registro', NULL);
        END IF;

        IF NOT EXISTS (
            SELECT 1 FROM pro_producto WHERE id = v_id_producto AND estado = 1
        ) THEN
            RETURN json_build_object(
                'error',
                'El producto ' || COALESCE(pro_etiqueta_producto(v_id_producto), '#' || v_id_producto)
                    || ' no existe o está inactivo',
                'registro',
                NULL
            );
        END IF;

        v_id_balon := NULLIF((v_detalle->>'id_balon')::INTEGER, 0);
        IF v_id_balon IS NOT NULL AND NOT v_es_nota_credito
           AND NOT (
               v_es_conversion_vsd
               AND EXISTS (
                   SELECT 1
                   FROM ven_comprobante_detalle od
                   WHERE od.id_comprobante = p_id_comprobante_origen
                     AND od.estado = 1
                     AND od.id_balon = v_id_balon
               )
           )
        THEN
            SELECT UPPER(TRIM(COALESCE(eb.nombre, '')))
            INTO v_nombre_estado_balon
            FROM bal_balon b
            LEFT JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
            WHERE b.id = v_id_balon AND b.estado = 1
            FOR UPDATE OF b;

            IF NOT FOUND THEN
                RETURN json_build_object(
                    'error',
                    format('El cilindro #%s no existe o está inactivo', v_id_balon),
                    'registro', NULL
                );
            END IF;

            IF v_nombre_estado_balon IN (
                'PENDIENTE_ENVIO', 'EN_TRANSITO', 'EN_MANTENIMIENTO',
                'DADO_DE_BAJA', 'ROBO', 'PRESTADO_CLIENTE', 'EN_PODER_CLIENTE',
                'ALQUILADO', 'EN_RECARGA_EXTERNA', 'POR_RECOGER'
            ) THEN
                RETURN json_build_object(
                    'error',
                    format(
                        'El cilindro no está disponible para venta (estado %s)',
                        LOWER(REPLACE(v_nombre_estado_balon, '_', ' '))
                    ),
                    'registro', NULL
                );
            END IF;
        END IF;

        SELECT
            REGEXP_REPLACE(UPPER(TRIM(COALESCE(um.nombre, ''))), '\.+$', ''),
            COALESCE(p.es_gas, FALSE),
            COALESCE(p.es_servicio, FALSE),
            COALESCE(p.afecta_stock, FALSE)
        INTO v_nombre_unidad, v_es_gas, v_es_servicio, v_afecta_stock
        FROM pro_producto p
        LEFT JOIN gen_lista_opciones um ON um.id = p.id_unidad_medida
        WHERE p.id = v_id_producto;

        IF NOT COALESCE(v_es_gas, FALSE)
           AND v_nombre_unidad IN ('UNID', 'NIU', 'UND', 'UNI', 'UNIDAD', 'UNIDADES', 'PZ', 'PZA', 'PIEZA', 'PIEZAS')
           AND v_cantidad <> TRUNC(v_cantidad)
        THEN
            RETURN json_build_object(
                'error',
                'La cantidad de ' || COALESCE(pro_etiqueta_producto(v_id_producto), '#' || v_id_producto)
                    || ' debe ser entera (unidad de medida UNID)',
                'registro',
                NULL
            );
        END IF;

        IF NOT ven_producto_mueve_kardex_venta(v_id_producto, v_detalle->>'descripcion') THEN
            v_afecta_stock := FALSE;
        END IF;

        IF v_afecta_stock AND NOT v_es_conversion_vsd AND v_codigo_tipo <> '08' THEN
            v_requiere_stock := TRUE;
        END IF;

        v_importe_linea := ROUND((v_cantidad * v_precio_unitario) - v_descuento_linea, 4);

        v_id_afectacion_igv := NULLIF((v_detalle->>'id_afectacion_igv')::INTEGER, 0);
        v_codigo_afectacion := NULL;

        IF v_id_afectacion_igv IS NOT NULL THEN
            SELECT lo.descripcion INTO v_codigo_afectacion
            FROM gen_lista_opciones lo
            WHERE lo.id = v_id_afectacion_igv
              AND lo.estado = 1;
        END IF;

        IF v_codigo_afectacion IS NULL OR TRIM(v_codigo_afectacion) = '' THEN
            SELECT lo.id, lo.descripcion
            INTO v_id_afectacion_igv, v_codigo_afectacion
            FROM gen_lista_opciones lo
            INNER JOIN gen_lista l ON lo.id_lista = l.id
            WHERE l.nombre = 'AfectacionIgv'
              AND lo.descripcion = '10'
              AND lo.estado = 1
            LIMIT 1;

            IF v_id_afectacion_igv IS NULL THEN
                RETURN json_build_object(
                    'error',
                    'Cada detalle debe indicar id_afectacion_igv (no se encontró Gravado 10 en catálogo)',
                    'registro',
                    NULL
                );
            END IF;
        END IF;

        IF v_codigo_afectacion = '10' THEN
            v_valor_linea := ROUND(v_importe_linea / (1 + v_porcentaje_igv / 100), 4);
            v_impuesto_linea := ROUND(v_importe_linea - v_valor_linea, 4);
        ELSE
            v_valor_linea := v_importe_linea;
            v_impuesto_linea := 0;
            IF v_codigo_afectacion = '20' THEN
                v_exonerado_total := v_exonerado_total + v_valor_linea;
            END IF;
        END IF;

        v_descuento_total := v_descuento_total + v_descuento_linea;
        v_valor_venta_total := v_valor_venta_total + v_valor_linea;
        v_igv_total := v_igv_total + v_impuesto_linea;
        v_sub_total := v_sub_total + v_importe_linea;
        v_total_importe := v_total_importe + v_importe_linea;
    END LOOP;

    IF v_es_nota_credito THEN
        FOR v_id_producto, v_cantidad IN
            SELECT
                (value->>'id_producto')::INTEGER,
                SUM(COALESCE((value->>'cantidad')::NUMERIC, 0))
            FROM json_array_elements(p_detalles)
            GROUP BY 1
        LOOP
            SELECT COALESCE(SUM(d.cantidad), 0)
            INTO v_qty_origen
            FROM ven_comprobante_detalle d
            WHERE d.id_comprobante = p_id_comprobante_origen
              AND d.id_producto = v_id_producto
              AND d.estado = 1;

            SELECT COALESCE(SUM(d.cantidad), 0)
            INTO v_qty_nc_previas
            FROM ven_comprobante nc
            INNER JOIN gen_lista_opciones tc
                ON tc.id = nc.id_tipo_comprobante
               AND tc.descripcion = '07'
            INNER JOIN ven_comprobante_detalle d
                ON d.id_comprobante = nc.id
               AND d.estado = 1
               AND d.id_producto = v_id_producto
            LEFT JOIN gen_lista_opciones es ON es.id = nc.id_estado_sunat
            WHERE nc.id_comprobante_origen = p_id_comprobante_origen
              AND nc.estado = 1
              AND COALESCE(es.nombre, '') NOT IN ('BAJA');

            -- Lo ya devuelto con una devolución interna también consume el saldo.
            v_qty_nc_previas := v_qty_nc_previas
                + ven_cantidad_devuelta_producto(p_id_comprobante_origen, v_id_producto);

            IF v_cantidad > (v_qty_origen - v_qty_nc_previas) THEN
                RETURN json_build_object(
                    'error',
                    format(
                        'La cantidad a acreditar de %s (%s) supera lo disponible para devolver (%s). Vendida: %s, ya acreditada o devuelta: %s',
                        COALESCE(pro_etiqueta_producto(v_id_producto), '#' || v_id_producto),
                        v_cantidad,
                        GREATEST(v_qty_origen - v_qty_nc_previas, 0),
                        v_qty_origen,
                        v_qty_nc_previas
                    ),
                    'registro',
                    NULL
                );
            END IF;
        END LOOP;
    END IF;

    IF v_requiere_stock THEN
        IF p_id_almacen IS NULL THEN
            RETURN json_build_object(
                'error',
                'Debe indicar el almacén para descontar stock de los productos',
                'registro',
                NULL
            );
        END IF;

        IF NOT EXISTS (
            SELECT 1 FROM gen_almacen WHERE id = p_id_almacen AND estado = 1
        ) THEN
            RETURN json_build_object('error', 'El almacén indicado no existe o está inactivo', 'registro', NULL);
        END IF;

        IF v_es_nota_credito THEN
            SELECT lo.id INTO v_id_tipo_mov_inv
            FROM gen_lista_opciones lo
            INNER JOIN gen_lista l ON lo.id_lista = l.id
            WHERE l.nombre = 'TipoMovInv' AND lo.nombre = 'INGRESO' AND lo.estado = 1
            LIMIT 1;

            IF v_id_tipo_mov_inv IS NULL THEN
                RETURN json_build_object(
                    'error',
                    'No se encontró el tipo de movimiento de inventario INGRESO',
                    'registro',
                    NULL
                );
            END IF;
        ELSE
            SELECT lo.id INTO v_id_tipo_mov_inv
            FROM gen_lista_opciones lo
            INNER JOIN gen_lista l ON lo.id_lista = l.id
            WHERE l.nombre = 'TipoMovInv' AND lo.nombre = 'SALIDA' AND lo.estado = 1
            LIMIT 1;

            IF v_id_tipo_mov_inv IS NULL THEN
                RETURN json_build_object(
                    'error',
                    'No se encontró el tipo de movimiento de inventario SALIDA',
                    'registro',
                    NULL
                );
            END IF;
        END IF;

        SELECT lo.nombre INTO v_nombre_tipo_venta
        FROM gen_lista_opciones lo
        WHERE lo.id = p_id_tipo_venta;

        IF NOT v_es_nota_credito THEN
            FOR v_id_producto, v_cantidad IN
                SELECT
                    (value->>'id_producto')::INTEGER,
                    SUM(COALESCE((value->>'cantidad')::NUMERIC, 0))
                FROM json_array_elements(p_detalles)
                GROUP BY 1
            LOOP
                IF NOT ven_producto_mueve_kardex_venta(v_id_producto, NULL) THEN
                    CONTINUE;
                END IF;

                SELECT COALESCE(s.stock, 0)
                INTO v_stock_disponible
                FROM pro_stock s
                WHERE s.id_almacen = p_id_almacen
                  AND s.id_producto = v_id_producto
                  AND s.estado = 1;

                IF COALESCE(v_stock_disponible, 0) < v_cantidad THEN
                    RETURN json_build_object(
                        'error',
                        format(
                            'Stock insuficiente del producto %s en el almacén (disponible: %s, solicitado: %s)',
                            COALESCE(pro_etiqueta_producto(v_id_producto), '#' || v_id_producto),
                            COALESCE(v_stock_disponible, 0),
                            v_cantidad
                        ),
                        'registro',
                        NULL
                    );
                END IF;
            END LOOP;
        END IF;
    END IF;

    IF p_id_medio_pago IS NULL AND p_id_condicion_pago IS NOT NULL THEN
        SELECT o.id INTO p_id_medio_pago
        FROM gen_condicion_pago cp
        JOIN gen_lista_opciones o ON UPPER(o.nombre) = 'CREDITO' AND o.estado = 1
        JOIN gen_lista l ON l.id = o.id_lista AND l.nombre = 'MedioPago'
        WHERE cp.id = p_id_condicion_pago
          AND (COALESCE(cp.dias_credito, 0) > 0 OR COALESCE(cp.numero_cuotas, 0) > 1)
        LIMIT 1;
    END IF;

    INSERT INTO ven_comprobante (
        id_tipo_comprobante, serie, numero,
        id_estado_sunat, id_tipo_operacion_sunat,
        id_comprobante_origen, id_motivo_nota,
        id_tipo_movimiento, id_tipo_venta,
        fecha, fecha_vencimiento, tipo_cambio,
        id_cliente, id_sucursal, id_almacen,
        id_condicion_pago, id_moneda, id_medio_pago,
        sub_total, descuento, valor_venta, igv, total_importe,
        exonerado, glosa, observaciones,
        periodo_contable, operacion, origen_pos, id_estado,
        id_usuario_creacion, id_usuario_modificacion,
        fecha_venta
    )
    VALUES (
        p_id_tipo_comprobante, v_serie, v_numero,
        v_id_estado_sunat, p_id_tipo_operacion_sunat,
        p_id_comprobante_origen, p_id_motivo_nota,
        p_id_tipo_movimiento, p_id_tipo_venta,
        p_fecha, p_fecha_vencimiento, COALESCE(p_tipo_cambio, 3.5),
        p_id_cliente, p_id_sucursal, p_id_almacen,
        p_id_condicion_pago, p_id_moneda, p_id_medio_pago,
        v_sub_total, v_descuento_total, v_valor_venta_total, v_igv_total, v_total_importe,
        v_exonerado_total, p_glosa, p_observaciones,
        p_periodo_contable, p_operacion, NULLIF(TRIM(p_origen_pos), ''), v_id_estado_doc,
        p_id_usuario_auditoria, p_id_usuario_auditoria,
        -- NULL = la venta es del mismo día de la emisión
        NULLIF(v_fecha_venta, p_fecha)
    )
    RETURNING id INTO v_id;

    v_item := 0;
    v_items_sin_kardex := ARRAY[]::INTEGER[];
    FOR v_detalle IN SELECT value FROM json_array_elements(p_detalles)
    LOOP
        v_item := v_item + 1;

        IF COALESCE((v_detalle->>'no_mueve_kardex')::BOOLEAN, FALSE) THEN
            v_items_sin_kardex := v_items_sin_kardex
                || COALESCE(NULLIF((v_detalle->>'item')::INTEGER, 0), v_item);
        END IF;

        v_id_producto := (v_detalle->>'id_producto')::INTEGER;
        v_cantidad := COALESCE((v_detalle->>'cantidad')::NUMERIC, 0);
        v_precio_unitario := COALESCE((v_detalle->>'precio_unitario')::NUMERIC, 0);
        v_descuento_linea := COALESCE((v_detalle->>'descuento')::NUMERIC, 0);
        v_porcentaje_igv := COALESCE((v_detalle->>'porcentaje_igv')::NUMERIC, 18);
        v_importe_linea := ROUND((v_cantidad * v_precio_unitario) - v_descuento_linea, 4);

        v_id_afectacion_igv := NULLIF((v_detalle->>'id_afectacion_igv')::INTEGER, 0);
        v_codigo_afectacion := NULL;

        IF v_id_afectacion_igv IS NOT NULL THEN
            SELECT lo.descripcion INTO v_codigo_afectacion
            FROM gen_lista_opciones lo
            WHERE lo.id = v_id_afectacion_igv
              AND lo.estado = 1;
        END IF;

        IF v_codigo_afectacion IS NULL OR TRIM(v_codigo_afectacion) = '' THEN
            SELECT lo.id, lo.descripcion
            INTO v_id_afectacion_igv, v_codigo_afectacion
            FROM gen_lista_opciones lo
            INNER JOIN gen_lista l ON lo.id_lista = l.id
            WHERE l.nombre = 'AfectacionIgv'
              AND lo.descripcion = '10'
              AND lo.estado = 1
            LIMIT 1;
        END IF;

        IF v_codigo_afectacion = '10' THEN
            v_valor_linea := ROUND(v_importe_linea / (1 + v_porcentaje_igv / 100), 4);
            v_impuesto_linea := ROUND(v_importe_linea - v_valor_linea, 4);
        ELSE
            v_valor_linea := v_importe_linea;
            v_impuesto_linea := 0;
        END IF;

        INSERT INTO ven_comprobante_detalle (
            id_comprobante, item, id_producto, descripcion, id_unidad_medida,
            cantidad, precio_unitario, descuento, valor_venta, porcentaje_igv,
            id_afectacion_igv, impuesto, importe,
            id_balon, capacidad_cilindro, id_estado_cilindro,
            id_usuario_creacion, id_usuario_modificacion
        )
        VALUES (
            v_id,
            COALESCE(NULLIF((v_detalle->>'item')::INTEGER, 0), v_item),
            v_id_producto,
            NULLIF(v_detalle->>'descripcion', ''),
            NULLIF((v_detalle->>'id_unidad_medida')::INTEGER, 0),
            v_cantidad,
            v_precio_unitario,
            v_descuento_linea,
            v_valor_linea,
            v_porcentaje_igv,
            v_id_afectacion_igv,
            v_impuesto_linea,
            v_importe_linea,
            NULLIF((v_detalle->>'id_balon')::INTEGER, 0),
            NULLIF((v_detalle->>'capacidad_cilindro')::NUMERIC, 0),
            NULLIF((v_detalle->>'id_estado_cilindro')::INTEGER, 0),
            p_id_usuario_auditoria,
            p_id_usuario_auditoria
        );
    END LOOP;

    IF v_es_conversion_vsd THEN
        SELECT lo.nombre INTO v_nombre_tipo_venta
        FROM gen_lista_opciones lo
        WHERE lo.id = p_id_tipo_venta;

        v_mov_result := inv_repuntar_documento(
            p_codigo_tipo_documento_origen_actual => ven_resolver_tipo_documento_ref(v_codigo_tipo_origen, v_nombre_tipo_venta),
            p_id_documento_origen_actual          => p_id_comprobante_origen,
            p_codigo_tipo_documento_origen_nuevo  => ven_resolver_tipo_documento_ref(v_codigo_tipo, v_nombre_tipo_venta),
            p_id_documento_origen_nuevo           => v_id,
            p_glosa                               => COALESCE(
                NULLIF(TRIM(p_glosa), ''),
                format('Salida por comprobante %s-%s (desde venta sin documento)', v_serie, v_numero)
            ),
            p_id_usuario_auditoria                => p_id_usuario_auditoria
        );

        IF v_mov_result->>'error' IS NOT NULL THEN
            RAISE EXCEPTION '%', v_mov_result->>'error';
        END IF;

        FOR v_id_producto, v_qty_origen, v_qty_nueva IN
            SELECT
                COALESCE(o.id_producto, n.id_producto) AS id_producto,
                COALESCE(o.cantidad, 0) AS qty_origen,
                COALESCE(n.cantidad, 0) AS qty_nueva
            FROM (
                SELECT d.id_producto, SUM(d.cantidad) AS cantidad
                FROM ven_comprobante_detalle d
                INNER JOIN pro_producto p ON p.id = d.id_producto
                WHERE d.id_comprobante = p_id_comprobante_origen
                  AND d.estado = 1
                  AND ven_producto_mueve_kardex_venta(p.id, d.descripcion)
                GROUP BY d.id_producto
            ) o
            FULL OUTER JOIN (
                SELECT
                    (value->>'id_producto')::INTEGER AS id_producto,
                    SUM(COALESCE((value->>'cantidad')::NUMERIC, 0)) AS cantidad
                FROM json_array_elements(p_detalles)
                GROUP BY (value->>'id_producto')::INTEGER
            ) n ON n.id_producto = o.id_producto
            INNER JOIN pro_producto p ON p.id = COALESCE(o.id_producto, n.id_producto)
            WHERE ven_producto_mueve_kardex_venta(p.id, NULL)
        LOOP
            v_delta_stock := v_qty_nueva - v_qty_origen;
            IF v_delta_stock = 0 THEN
                CONTINUE;
            END IF;

            IF v_delta_stock > 0 THEN
                SELECT COALESCE(s.stock, 0)
                INTO v_stock_disponible
                FROM pro_stock s
                WHERE s.id_almacen = p_id_almacen
                  AND s.id_producto = v_id_producto
                  AND s.estado = 1;

                IF COALESCE(v_stock_disponible, 0) < v_delta_stock THEN
                    RAISE EXCEPTION
                        'Stock insuficiente del producto % en el almacén (disponible: %, solicitado: %)',
                        COALESCE(pro_etiqueta_producto(v_id_producto), '#' || v_id_producto),
                        COALESCE(v_stock_disponible, 0),
                        v_delta_stock;
                END IF;

                v_mov_result := inv_registrar_movimiento(
                    p_naturaleza => 'PRODUCTO',
                    p_codigo_tipo_movimiento => 'SALIDA',
                    p_fecha => p_fecha,
                    p_id_producto => v_id_producto,
                    p_cantidad => v_delta_stock,
                    p_id_almacen_origen => p_id_almacen,
                    p_codigo_tipo_documento_origen => ven_resolver_tipo_documento_ref(v_codigo_tipo, v_nombre_tipo_venta),
                    p_id_documento_origen => v_id,
                    p_glosa => format('Ajuste conversión %s-%s (+)', v_serie, v_numero),
                    p_id_usuario_auditoria => p_id_usuario_auditoria,
                    p_forzar => TRUE
                );
            ELSE
                v_mov_result := inv_registrar_movimiento(
                    p_naturaleza => 'PRODUCTO',
                    p_codigo_tipo_movimiento => 'INGRESO',
                    p_fecha => p_fecha,
                    p_id_producto => v_id_producto,
                    p_cantidad => ABS(v_delta_stock),
                    p_id_almacen_origen => p_id_almacen,
                    p_codigo_tipo_documento_origen => ven_resolver_tipo_documento_ref(v_codigo_tipo, v_nombre_tipo_venta),
                    p_id_documento_origen => v_id,
                    p_glosa => format('Ajuste conversión %s-%s (-)', v_serie, v_numero),
                    p_id_usuario_auditoria => p_id_usuario_auditoria,
                    p_forzar => TRUE
                );
            END IF;

            IF v_mov_result->>'error' IS NOT NULL THEN
                RAISE EXCEPTION '%', v_mov_result->>'error';
            END IF;
        END LOOP;
    ELSIF v_requiere_stock THEN
        v_glosa_mov := COALESCE(
            NULLIF(TRIM(p_glosa), ''),
            CASE
                WHEN v_es_nota_credito THEN
                    format('Ingreso por nota de crédito %s-%s', v_serie, v_numero)
                ELSE
                    format('Salida por comprobante %s-%s', v_serie, v_numero)
            END
        );

        FOR v_id_detalle, v_id_producto, v_cantidad, v_detalle IN
            SELECT d.id, d.id_producto, d.cantidad, to_json(d.*)
            FROM ven_comprobante_detalle d
            WHERE d.id_comprobante = v_id AND d.estado = 1
            ORDER BY d.id
        LOOP
            SELECT ven_producto_mueve_kardex_venta(v_id_producto, v_detalle->>'descripcion')
            INTO v_afecta_stock;

            IF (v_detalle->>'item')::INTEGER = ANY(v_items_sin_kardex) THEN
                CONTINUE;
            END IF;

            IF v_es_nota_credito
               AND p_id_comprobante_origen IS NOT NULL
               AND EXISTS (
                    SELECT 1
                    FROM ven_comprobante_detalle od
                    WHERE od.id_comprobante = p_id_comprobante_origen
                      AND od.estado = 1
                      AND od.id_producto = v_id_producto
                      AND od.id_balon IS NOT NULL
               ) THEN
                CONTINUE;
            END IF;

            IF NOT v_afecta_stock THEN
                CONTINUE;
            END IF;

            IF v_es_nota_credito
               AND p_id_comprobante_origen IS NOT NULL
               AND EXISTS (
                   SELECT 1
                   FROM ven_comprobante_detalle od
                   WHERE od.id_comprobante = p_id_comprobante_origen
                     AND od.id_producto = v_id_producto
                     AND od.id_balon IS NOT NULL
                     AND od.estado = 1
               )
            THEN
                CONTINUE;
            END IF;

            v_mov_result := inv_registrar_movimiento(
                p_naturaleza => 'PRODUCTO',
                p_codigo_tipo_movimiento => CASE WHEN v_es_nota_credito THEN 'INGRESO' ELSE 'SALIDA' END,
                p_fecha => p_fecha,
                p_id_producto => v_id_producto,
                p_cantidad => v_cantidad,
                p_id_almacen_origen => p_id_almacen,
                p_codigo_tipo_documento_origen => ven_resolver_tipo_documento_ref(v_codigo_tipo, v_nombre_tipo_venta),
                p_id_documento_origen => v_id,
                p_glosa => v_glosa_mov,
                p_id_usuario_auditoria => p_id_usuario_auditoria,
                p_id_documento_detalle => v_id_detalle
            );

            IF v_mov_result->>'error' IS NOT NULL THEN
                RAISE EXCEPTION '%', v_mov_result->>'error';
            END IF;
            IF COALESCE((v_mov_result->>'creado')::boolean, TRUE) IS NOT TRUE THEN
                RAISE EXCEPTION 'No se registró el movimiento de stock (duplicado) para el producto %', v_id_producto;
            END IF;
        END LOOP;
    END IF;

    IF p_cuotas IS NOT NULL AND json_typeof(p_cuotas) = 'array' THEN
        FOR v_cuota IN SELECT value FROM json_array_elements(p_cuotas)
        LOOP
            v_numero_cuota := COALESCE((v_cuota->>'numero_cuota')::INTEGER, 0);
            IF v_numero_cuota <= 0 THEN
                CONTINUE;
            END IF;

            INSERT INTO ven_cuotas (
                id_comprobante, numero_cuota, fecha_vencimiento, monto,
                monto_pagado, id_estado,
                id_usuario_creacion, id_usuario_modificacion
            )
            VALUES (
                v_id,
                v_numero_cuota,
                (v_cuota->>'fecha_vencimiento')::DATE,
                COALESCE((v_cuota->>'monto')::NUMERIC, 0),
                COALESCE((v_cuota->>'monto_pagado')::NUMERIC, 0),
                COALESCE(NULLIF((v_cuota->>'id_estado')::INTEGER, 0), v_id_estado_cuota),
                p_id_usuario_auditoria,
                p_id_usuario_auditoria
            );
        END LOOP;
    END IF;

    IF v_es_conversion_vsd AND p_id_comprobante_origen IS NOT NULL THEN
        UPDATE fin_cuenta
        SET
            id_comprobante_venta = v_id,
            numero_comprobante = v_serie || '-' || v_numero,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_comprobante_venta = p_id_comprobante_origen
          AND estado = 1;
    END IF;

    IF NOT v_es_nota_credito
       AND p_id_condicion_pago IS NOT NULL
       AND COALESCE(v_total_importe, 0) > 0
    THEN
        SELECT
            COALESCE(cp.dias_credito, 0),
            COALESCE(cp.numero_cuotas, 0),
            cp.dia_mes_pago
        INTO v_dias_credito, v_numero_cuotas, v_dia_mes_pago
        FROM gen_condicion_pago cp
        WHERE cp.id = p_id_condicion_pago
          AND cp.estado = 1;

        IF v_dias_credito > 0 OR v_numero_cuotas > 1 THEN
            IF EXISTS (
                SELECT 1
                FROM cli_clientes c
                WHERE c.id = p_id_cliente
                  AND UPPER(COALESCE(c.codigo_interno, '')) = 'CVARIOS'
            ) THEN
                RAISE EXCEPTION
                    'No se puede vender a crédito a Clientes Varios. Selecciona un cliente identificado.';
            END IF;

            IF NOT EXISTS (
                SELECT 1
                FROM fin_cuenta fc
                WHERE fc.id_comprobante_venta = v_id
                  AND fc.estado = 1
            ) THEN
                IF v_numero_cuotas > 1 THEN
                    IF v_dia_mes_pago IS NULL OR v_dia_mes_pago < 1 OR v_dia_mes_pago > 31 THEN
                        RAISE EXCEPTION
                            'La condición de pago en cuotas requiere día del mes a cobrar (1 a 31).';
                    END IF;

                    IF p_fecha_vencimiento IS NOT NULL THEN
                        v_fecha_primera_cuota := p_fecha_vencimiento;
                    ELSIF v_dias_credito > 0 THEN
                        v_fecha_primera_cuota := COALESCE(p_fecha, CURRENT_DATE) + v_dias_credito;
                    ELSE
                        v_mes_base := date_trunc('month', COALESCE(p_fecha, CURRENT_DATE))::date;
                        v_ultimo_dia_mes := (v_mes_base + INTERVAL '1 month - 1 day')::date;
                        v_fecha_primera_cuota := LEAST(
                            (v_mes_base + ((v_dia_mes_pago - 1) * INTERVAL '1 day'))::date,
                            v_ultimo_dia_mes
                        );
                        IF v_fecha_primera_cuota < COALESCE(p_fecha, CURRENT_DATE) THEN
                            v_mes_base := (v_mes_base + INTERVAL '1 month')::date;
                            v_ultimo_dia_mes := (v_mes_base + INTERVAL '1 month - 1 day')::date;
                            v_fecha_primera_cuota := LEAST(
                                (v_mes_base + ((v_dia_mes_pago - 1) * INTERVAL '1 day'))::date,
                                v_ultimo_dia_mes
                            );
                        END IF;
                    END IF;

                    UPDATE ven_comprobante
                    SET fecha_vencimiento = v_fecha_primera_cuota
                    WHERE id = v_id
                      AND fecha_vencimiento IS NULL;

                    v_cxc_result := fin_crear_cuenta_cuotas(
                        'COBRAR',
                        p_id_cliente,
                        NULL,
                        COALESCE(p_fecha, CURRENT_DATE),
                        v_total_importe,
                        v_numero_cuotas,
                        v_fecha_primera_cuota,
                        v_dia_mes_pago,
                        format(
                            'CxC en %s cuotas (día %s) %s-%s',
                            v_numero_cuotas,
                            v_dia_mes_pago,
                            v_serie,
                            v_numero
                        ),
                        NULL,
                        NULL,
                        NULL,
                        v_serie || '-' || v_numero,
                        p_id_usuario_auditoria,
                        v_id
                    );

                    IF v_cxc_result->>'error' IS NOT NULL THEN
                        RAISE EXCEPTION '%', v_cxc_result->>'error';
                    END IF;
                ELSE
                    v_fecha_venc_cxc := COALESCE(
                        p_fecha_vencimiento,
                        (COALESCE(p_fecha, CURRENT_DATE) + v_dias_credito)
                    );

                    IF p_fecha_vencimiento IS NULL THEN
                        UPDATE ven_comprobante
                        SET fecha_vencimiento = v_fecha_venc_cxc
                        WHERE id = v_id;
                    END IF;

                    SELECT glo.id
                    INTO v_id_tipo_cobrar
                    FROM gen_lista_opciones glo
                    JOIN gen_lista gl ON gl.id = glo.id_lista
                    WHERE gl.nombre = 'TipoCuentaFinanciera'
                      AND glo.nombre = 'COBRAR'
                      AND glo.estado = 1
                    LIMIT 1;

                    IF v_id_tipo_cobrar IS NULL THEN
                        RAISE EXCEPTION
                            'No está configurado el tipo de cuenta COBRAR (TipoCuentaFinanciera).';
                    END IF;

                    INSERT INTO fin_cuenta (
                        id_tipo_cuenta,
                        id_tercero,
                        id_comprobante_venta,
                        numero_comprobante,
                        fecha_emision,
                        fecha_vencimiento,
                        monto_pendiente,
                        monto_abonado,
                        monto_saldo,
                        descripcion,
                        id_usuario_creacion,
                        id_usuario_modificacion
                    ) VALUES (
                        v_id_tipo_cobrar,
                        p_id_cliente,
                        v_id,
                        v_serie || '-' || v_numero,
                        COALESCE(p_fecha, CURRENT_DATE),
                        v_fecha_venc_cxc,
                        v_total_importe,
                        0,
                        v_total_importe,
                        format(
                            'CxC por venta a crédito (%s días) %s-%s',
                            v_dias_credito,
                            v_serie,
                            v_numero
                        ),
                        p_id_usuario_auditoria,
                        p_id_usuario_auditoria
                    );
                END IF;
            END IF;
        END IF;
    END IF;

    IF v_es_nota_credito
       AND p_id_comprobante_origen IS NOT NULL
       AND COALESCE(v_total_importe, 0) > 0
    THEN
        PERFORM fin_abonar_por_nota_credito(
            p_id_comprobante_origen,
            v_id,
            v_total_importe,
            p_id_usuario_auditoria
        );

        -- La custodia del origen (préstamos, alquileres, órdenes de salida,
        -- cilindros) NO se cierra aquí: una NC solo tiene efecto cuando SUNAT
        -- la acepta. ven_registrar_respuesta_sunat llama a
        -- ven_aplicar_nc_aceptada en ese momento. Antes se cerraba al crear y,
        -- si SUNAT rechazaba, el cilindro quedaba DISPONIBLE y el préstamo
        -- devuelto aunque la factura seguía vigente.
    END IF;

    IF p_efectos_pos IS NOT NULL AND p_efectos_pos::TEXT NOT IN ('null', '{}', '[]') THEN
        PERFORM ven_aplicar_efectos_pos(v_id, p_efectos_pos, p_id_usuario_auditoria);
    END IF;

    IF NOT v_es_nota_credito
       AND EXISTS (
           SELECT 1
           FROM ven_comprobante_detalle d
           WHERE d.id_comprobante = v_id
             AND d.estado = 1
             AND d.id_balon IS NOT NULL
             AND COALESCE(d.descripcion, '') !~* 'garant[ií]a'
       )
    THEN
        SELECT lo.id INTO v_id_estado_pendiente_envio
        FROM gen_lista_opciones lo
        INNER JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'EstadoBalon' AND UPPER(lo.nombre) = 'PENDIENTE_ENVIO' AND lo.estado = 1
        LIMIT 1;

        IF v_id_estado_pendiente_envio IS NULL THEN
            RAISE EXCEPTION 'Falta el estado PENDIENTE_ENVIO en el catálogo EstadoBalon';
        END IF;

        SELECT lo.id INTO v_id_estado_disponible
        FROM gen_lista_opciones lo
        INNER JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'EstadoBalon' AND UPPER(lo.nombre) = 'DISPONIBLE' AND lo.estado = 1
        LIMIT 1;

        IF v_id_estado_disponible IS NOT NULL THEN
            UPDATE bal_balon b
            SET id_estado_balon = v_id_estado_pendiente_envio,
                id_usuario_modificacion = p_id_usuario_auditoria,
                fecha_modificacion = NOW()
            FROM ven_comprobante_detalle d
            WHERE d.id_comprobante = v_id
              AND d.estado = 1
              AND d.id_balon = b.id
              AND b.estado = 1
              AND COALESCE(d.descripcion, '') !~* 'garant[ií]a'
              AND b.id_estado_balon = v_id_estado_disponible;
        END IF;
    END IF;

    v_err_pagos := ven_sincronizar_pagos_comprobante(v_id, p_pagos, p_id_usuario_auditoria);
    IF v_err_pagos IS NOT NULL THEN
        RAISE EXCEPTION '%', v_err_pagos USING ERRCODE = '22023';
    END IF;

    IF NOT v_mueve_efectivo AND NOT v_desde_vsd THEN
        PERFORM fin_caja_refrescar_cerrada(
            v_fecha_venta,
            p_id_sucursal,
            v_total_importe,
            'Se registró ' || ven_describir_comprobante(v_id),
            p_id_usuario_auditoria
        );
    END IF;

    RETURN ven_obtener_comprobante(v_id);
END;
$function$;


-- ==== funciones/ventas/ven_actualizar_comprobante.sql ====
-- Actualiza comprobante
DROP FUNCTION IF EXISTS public.ven_actualizar_comprobante (
  p_id integer,
  p_fecha date,
  p_id_cliente integer,
  p_detalles json,
  p_id_tipo_operacion_sunat integer,
  p_id_comprobante_origen integer,
  p_id_motivo_nota integer,
  p_id_tipo_movimiento integer,
  p_id_tipo_venta integer,
  p_fecha_vencimiento date,
  p_tipo_cambio numeric,
  p_id_sucursal integer,
  p_id_almacen integer,
  p_id_condicion_pago integer,
  p_id_moneda integer,
  p_id_medio_pago integer,
  p_glosa character varying,
  p_observaciones character varying,
  p_periodo_contable character varying,
  p_operacion character varying,
  p_id_estado integer,
  p_cuotas json,
  p_id_usuario_auditoria integer,
  p_origen_pos character varying,
  p_pagos json,
  p_motivo_correccion varchar,
  p_version_esperada varchar
);

-- Firma vigente (con reemplazo de balones). La anterior se elimina arriba: si
-- quedaran ambas, la llamada con 27 argumentos sería ambigua.
DROP FUNCTION IF EXISTS public.ven_actualizar_comprobante (
  p_id integer,
  p_fecha date,
  p_id_cliente integer,
  p_detalles json,
  p_id_tipo_operacion_sunat integer,
  p_id_comprobante_origen integer,
  p_id_motivo_nota integer,
  p_id_tipo_movimiento integer,
  p_id_tipo_venta integer,
  p_fecha_vencimiento date,
  p_tipo_cambio numeric,
  p_id_sucursal integer,
  p_id_almacen integer,
  p_id_condicion_pago integer,
  p_id_moneda integer,
  p_id_medio_pago integer,
  p_glosa character varying,
  p_observaciones character varying,
  p_periodo_contable character varying,
  p_operacion character varying,
  p_id_estado integer,
  p_cuotas json,
  p_id_usuario_auditoria integer,
  p_origen_pos character varying,
  p_pagos json,
  p_motivo_correccion varchar,
  p_version_esperada varchar,
  p_cambios_balon jsonb
);

CREATE OR REPLACE FUNCTION public.ven_actualizar_comprobante (
  p_id integer,
  p_fecha date DEFAULT NULL::date,
  p_id_cliente integer DEFAULT NULL::integer,
  p_detalles json DEFAULT NULL::json,
  p_id_tipo_operacion_sunat integer DEFAULT NULL::integer,
  p_id_comprobante_origen integer DEFAULT NULL::integer,
  p_id_motivo_nota integer DEFAULT NULL::integer,
  p_id_tipo_movimiento integer DEFAULT NULL::integer,
  p_id_tipo_venta integer DEFAULT NULL::integer,
  p_fecha_vencimiento date DEFAULT NULL::date,
  p_tipo_cambio numeric DEFAULT NULL::numeric,
  p_id_sucursal integer DEFAULT NULL::integer,
  p_id_almacen integer DEFAULT NULL::integer,
  p_id_condicion_pago integer DEFAULT NULL::integer,
  p_id_moneda integer DEFAULT NULL::integer,
  p_id_medio_pago integer DEFAULT NULL::integer,
  p_glosa character varying DEFAULT NULL::character varying,
  p_observaciones character varying DEFAULT NULL::character varying,
  p_periodo_contable character varying DEFAULT NULL::character varying,
  p_operacion character varying DEFAULT NULL::character varying,
  p_id_estado integer DEFAULT NULL::integer,
  p_cuotas json DEFAULT NULL::json,
  p_id_usuario_auditoria integer DEFAULT NULL::integer,
  p_origen_pos character varying DEFAULT NULL::character varying,
  p_pagos json DEFAULT NULL::json,
  p_motivo_correccion varchar DEFAULT NULL,
  p_version_esperada varchar DEFAULT NULL,
  -- [{ "idBalonActual": n, "idBalonNuevo": m }]: reemplazo de cilindros reservados del detalle.
  p_cambios_balon jsonb DEFAULT NULL
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_err_pagos TEXT;
    v_antes JSONB;
    v_edicion_segura BOOLEAN;
    v_dependencias BOOLEAN;
    v_version TEXT;
    v_estado_sunat VARCHAR;
    v_detalle JSON;
    v_cuota JSON;
    v_item INTEGER;
    v_id_producto INTEGER;
    v_cantidad NUMERIC(12,4);
    v_precio_unitario NUMERIC(12,6);
    v_descuento_linea NUMERIC(12,4);
    v_porcentaje_igv NUMERIC(6,4);
    v_valor_linea NUMERIC(12,4);
    v_impuesto_linea NUMERIC(12,4);
    v_importe_linea NUMERIC(12,4);
    v_codigo_afectacion VARCHAR;
    v_descuento_total NUMERIC(12,4) := 0;
    v_valor_venta_total NUMERIC(12,4) := 0;
    v_igv_total NUMERIC(12,4) := 0;
    v_sub_total NUMERIC(12,4) := 0;
    v_total_importe NUMERIC(12,4) := 0;
    v_exonerado_total NUMERIC(12,4) := 0;
    v_id_estado_cuota INTEGER;
    v_numero_cuota INTEGER;
    v_recalcular BOOLEAN := FALSE;
    v_codigo_tipo VARCHAR;
    v_serie VARCHAR;
    v_numero VARCHAR;
    v_fecha DATE;
    v_id_almacen_actual INTEGER;
    v_id_almacen_nuevo INTEGER;
    v_id_tipo_venta INTEGER;
    v_es_nota_credito BOOLEAN := FALSE;
    v_mueve_stock BOOLEAN := FALSE;
    v_afecta_stock BOOLEAN;
    v_id_tipo_mov_salida INTEGER;
    v_id_tipo_mov_ingreso INTEGER;
    v_nombre_tipo_venta VARCHAR;
    v_qty_antigua NUMERIC(12,4);
    v_qty_nueva NUMERIC(12,4);
    v_delta_stock NUMERIC(12,4);
    v_stock_disponible NUMERIC(12,4);
    v_mov_result JSON;
    v_id_tipo_mov_aplicar INTEGER;
    v_cantidad_aplicar NUMERIC(12,4);
    v_nombre_unidad VARCHAR;
    v_es_gas BOOLEAN;
    -- Líneas atadas a balones, gas, alquiler o garantía: solo admiten cambio de precio.
    v_items_bloqueados INTEGER[] := ARRAY[]::INTEGER[];
    v_bloqueadas_antes JSONB;
    v_bloqueadas_nuevas JSONB;
    -- Caja: el arqueo se calcula con las líneas de cobro de la venta.
    v_total_anterior NUMERIC(12,4);
    v_total_nuevo NUMERIC(12,4);
    v_fecha_anterior DATE;
    v_id_sucursal_anterior INTEGER;
    v_id_sucursal_nueva INTEGER;
    v_afecta_caja BOOLEAN;
    v_lineas_pago INTEGER;
    v_fecha_caja DATE;
    v_id_sucursal_caja INTEGER;
    -- Reemplazo de balones
    v_cambio JSONB;
    v_id_balon_actual INTEGER;
    v_id_balon_nuevo INTEGER;
BEGIN
    SET TIME ZONE 'America/Lima';
    PERFORM ven_validar_edicion_pre_emision(p_id);
    SELECT xmin::text INTO v_version FROM ven_comprobante WHERE id = p_id AND estado = 1 FOR UPDATE;
    v_antes := ven_obtener_comprobante(p_id)::jsonb;

    SELECT
        es.nombre,
        tc.descripcion,
        c.serie,
        c.numero,
        c.fecha,
        c.id_almacen,
        c.id_tipo_venta
    INTO
        v_estado_sunat,
        v_codigo_tipo,
        v_serie,
        v_numero,
        v_fecha,
        v_id_almacen_actual,
        v_id_tipo_venta
    FROM ven_comprobante c
    LEFT JOIN gen_lista_opciones es ON c.id_estado_sunat = es.id
    LEFT JOIN gen_lista_opciones tc ON c.id_tipo_comprobante = tc.id
    WHERE c.id = p_id AND c.estado = 1;

    IF v_estado_sunat IS NULL THEN
        RETURN json_build_object('registro', NULL);
    END IF;

    IF v_estado_sunat IN ('ACEPTADO', 'BAJA') THEN
        RETURN json_build_object(
            'error', 'No se puede editar un comprobante con estado SUNAT ' || v_estado_sunat,
            'registro', NULL
        );
    END IF;

    -- [devoluciones] Con devoluciones vigentes no se edita: primero se anulan.
    IF ven_devoluciones_vigentes(p_id) IS NOT NULL THEN
        RETURN json_build_object('error',
            format('La venta tiene devoluciones vigentes (%s): anúlalas antes de editarla', ven_devoluciones_vigentes(p_id)),
            'registro', NULL);
    END IF;
    -- [/devoluciones]

    IF v_codigo_tipo IN ('NV', 'VSD') AND EXISTS (
        SELECT 1
        FROM ven_comprobante
        WHERE id_comprobante_origen = p_id
          AND estado = 1
    ) THEN
        RETURN json_build_object(
            'error',
            'No se puede editar una venta sin documento que ya fue convertida a boleta/factura',
            'registro',
            NULL
        );
    END IF;

    v_edicion_segura := v_codigo_tipo IN ('NV', 'VSD', '01', '03');
    v_dependencias := EXISTS (SELECT 1 FROM ven_comprobante_detalle WHERE id_comprobante = p_id AND estado = 1 AND (id_balon IS NOT NULL OR COALESCE(descripcion,'') ~* 'garant[ií]a'))
        OR EXISTS (SELECT 1 FROM bal_prestamo WHERE id_comprobante_venta = p_id AND estado = 1)
        OR EXISTS (SELECT 1 FROM bal_movimiento_recarga WHERE id_comprobante = p_id AND estado = 1)
        OR EXISTS (SELECT 1 FROM bal_alquiler WHERE id_comprobante_venta = p_id AND estado = 1)
        OR EXISTS (SELECT 1 FROM ven_vsd_operacion WHERE id_comprobante = p_id AND tipo = 'CAMBIO_BALON')
        OR EXISTS (SELECT 1 FROM doc_salida WHERE id_venta = p_id AND estado = 1);
    IF v_edicion_segura THEN
        IF p_id_usuario_auditoria IS NULL OR length(btrim(COALESCE(p_motivo_correccion, ''))) < 5 THEN
            RAISE EXCEPTION 'Indique el motivo de la corrección (mínimo 5 caracteres) y el usuario';
        END IF;
        IF p_version_esperada IS NULL OR p_version_esperada <> v_version THEN
            RAISE EXCEPTION 'La venta cambió desde que se abrió. Recargue y revise los datos';
        END IF;
        IF p_id_comprobante_origen IS NOT NULL OR p_id_tipo_venta IS NOT NULL OR p_id_estado IS NOT NULL THEN
            RAISE EXCEPTION 'No se puede cambiar el origen, tipo o estado de una venta mediante corrección';
        END IF;
    END IF;

    -- ---- Reemplazo de balones del detalle ----
    -- Se aplica antes de validar el detalle: las líneas que llegan ya traen el
    -- balón nuevo. Cada cambio es una corrección (ven_cambiar_balon_vsd) que no mueve gas:
    -- el anterior vuelve a DISPONIBLE y el nuevo toma su lugar.
    --   * PENDIENTE_ENVIO (reservado para despacho) → CORRECCION_RESERVA.
    --   * Ya con el cliente (mostrador: EN_PODER_CLIENTE / PRESTADO_CLIENTE) →
    --     CORRECCION_REGISTRO: se registró otro código; el préstamo pasa al correcto.
    IF p_cambios_balon IS NOT NULL AND jsonb_typeof(p_cambios_balon) = 'array'
       AND jsonb_array_length(p_cambios_balon) > 0 THEN
        IF NOT v_edicion_segura THEN
            RAISE EXCEPTION 'Solo se pueden reemplazar balones en ventas, facturas o boletas';
        END IF;
        IF (SELECT count(*) FROM jsonb_array_elements(p_cambios_balon) e) <>
           (SELECT count(DISTINCT (e->>'idBalonActual')::integer) FROM jsonb_array_elements(p_cambios_balon) e)
           OR (SELECT count(*) FROM jsonb_array_elements(p_cambios_balon) e) <>
           (SELECT count(DISTINCT (e->>'idBalonNuevo')::integer) FROM jsonb_array_elements(p_cambios_balon) e) THEN
            RAISE EXCEPTION 'Cada balón solo puede reemplazarse una vez y por un cilindro distinto en la misma corrección';
        END IF;

        FOR v_cambio IN SELECT e FROM jsonb_array_elements(p_cambios_balon) e
        LOOP
            v_id_balon_actual := NULLIF(v_cambio->>'idBalonActual', '')::integer;
            v_id_balon_nuevo := NULLIF(v_cambio->>'idBalonNuevo', '')::integer;

            IF v_id_balon_actual IS NULL OR v_id_balon_nuevo IS NULL OR v_id_balon_actual = v_id_balon_nuevo THEN
                RAISE EXCEPTION 'Indique el balón a reemplazar y uno distinto como reemplazo';
            END IF;
            IF NOT EXISTS (SELECT 1 FROM ven_comprobante_detalle
                WHERE id_comprobante = p_id AND estado = 1 AND id_balon = v_id_balon_actual) THEN
                RAISE EXCEPTION 'El balón % no está en el detalle de esta venta', COALESCE(
                    (SELECT codigo_balon FROM bal_balon WHERE id = v_id_balon_actual), '#' || v_id_balon_actual);
            END IF;
            -- Sin despacho asignado: ni en una orden de salida en borrador o con reparto
            -- pendiente (ven_cambiar_balon_vsd ya revisa actividades pendientes).
            IF EXISTS (
                SELECT 1
                FROM doc_salida_detalle dd
                JOIN doc_salida d ON d.id = dd.id_doc_salida AND d.estado = 1
                JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
                WHERE dd.id_balon = v_id_balon_nuevo AND dd.estado = 1
                  AND ec.nombre <> 'ANULADA'
                  AND (ec.nombre = 'BORRADOR' OR EXISTS (
                      SELECT 1 FROM age_actividad a
                      JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
                      WHERE a.id_doc_salida = d.id AND a.estado = 1
                        AND ea.nombre NOT IN ('REALIZADA', 'CANCELADA')))
            ) THEN
                RAISE EXCEPTION 'El balón % ya está asignado a un despacho pendiente', COALESCE(
                    (SELECT codigo_balon FROM bal_balon WHERE id = v_id_balon_nuevo), '#' || v_id_balon_nuevo);
            END IF;

            PERFORM ven_cambiar_balon_vsd(p_id, jsonb_build_object(
                'tipoOperacion', CASE WHEN (
                    SELECT eb.nombre FROM bal_balon b
                    JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
                    WHERE b.id = v_id_balon_actual
                ) = 'PENDIENTE_ENVIO' THEN 'CORRECCION_RESERVA' ELSE 'CORRECCION_REGISTRO' END,
                'solicitud', gen_random_uuid(),
                'versionEsperada', (SELECT xmin::text FROM ven_comprobante WHERE id = p_id),
                'idBalonActual', v_id_balon_actual,
                'idBalonNuevo', v_id_balon_nuevo,
                'idAlmacen', v_id_almacen_actual,
                'cantidadGasDevuelta', 0,
                'cantidadGasSalida', 0,
                'condicionDevolucion', 'DISPONIBLE',
                'motivo', btrim(p_motivo_correccion)
            ), p_id_usuario_auditoria);
        END LOOP;
    END IF;
    -- Ítems: una línea que trae el ítem de una línea vigente lo conserva; las nuevas
    -- (o un ítem repetido) toman uno libre después del mayor usado en el comprobante.
    IF p_detalles IS NOT NULL AND json_typeof(p_detalles) = 'array' THEN
        SELECT json_agg(x.v ORDER BY x.o) INTO p_detalles
        FROM (
            SELECT k.o, jsonb_set(k.v, '{item}', to_jsonb(CASE WHEN k.conserva THEN k.it
                ELSE m.max_item + row_number() OVER (PARTITION BY k.conserva ORDER BY k.o) END)) AS v
            FROM (
                SELECT j.o, j.v, j.it,
                    (j.it IS NOT NULL
                     AND EXISTS (SELECT 1 FROM ven_comprobante_detalle d
                         WHERE d.id_comprobante = p_id AND d.estado = 1 AND d.item = j.it)
                     AND row_number() OVER (PARTITION BY j.it ORDER BY j.o) = 1) AS conserva
                FROM (
                    SELECT e.value::jsonb AS v, e.ordinality AS o,
                        NULLIF(e.value->>'item', '')::integer AS it
                    FROM json_array_elements(p_detalles) WITH ORDINALITY e(value, ordinality)
                ) j
            ) k
            CROSS JOIN (SELECT COALESCE(MAX(item), 0) AS max_item
                FROM ven_comprobante_detalle WHERE id_comprobante = p_id) m
        ) x;
    END IF;

    IF v_dependencias THEN
        SELECT COALESCE(array_agg(d.item), ARRAY[]::INTEGER[]) INTO v_items_bloqueados
        FROM ven_comprobante_detalle d
        LEFT JOIN pro_producto p ON p.id = d.id_producto
        WHERE d.id_comprobante = p_id AND d.estado = 1
          AND (d.id_balon IS NOT NULL
               OR COALESCE(d.descripcion, '') ~* 'garant[ií]a'
               OR COALESCE(p.es_gas, FALSE)
               OR COALESCE(p.es_alquilable, FALSE));
    END IF;

    IF v_dependencias AND p_detalles IS NOT NULL THEN
        SELECT jsonb_agg(jsonb_build_array(d.item, d.id_producto, d.cantidad, d.id_balon,
                 d.id_unidad_medida, d.capacidad_cilindro, d.id_estado_cilindro,
                 COALESCE(d.descripcion, '')) ORDER BY d.item)
        INTO v_bloqueadas_antes
        FROM ven_comprobante_detalle d
        WHERE d.id_comprobante = p_id AND d.estado = 1 AND d.item = ANY(v_items_bloqueados);

        SELECT jsonb_agg(jsonb_build_array((j.value->>'item')::integer,
                 (j.value->>'id_producto')::integer, (j.value->>'cantidad')::numeric,
                 NULLIF((j.value->>'id_balon')::integer, 0), NULLIF((j.value->>'id_unidad_medida')::integer, 0),
                 NULLIF((j.value->>'capacidad_cilindro')::numeric, 0), NULLIF((j.value->>'id_estado_cilindro')::integer, 0),
                 COALESCE(j.value->>'descripcion', '')) ORDER BY (j.value->>'item')::integer)
        INTO v_bloqueadas_nuevas
        FROM json_array_elements(p_detalles) j
        WHERE (j.value->>'item')::integer = ANY(v_items_bloqueados);

        IF v_bloqueadas_antes IS DISTINCT FROM v_bloqueadas_nuevas THEN
            RAISE EXCEPTION 'Las líneas con balón, gas, alquiler o garantía vinculados no se pueden quitar ni cambiar de producto o cantidad. Use Cambio de balón para el movimiento físico; sí puede corregir su precio y agregar o editar los demás productos';
        END IF;

        IF EXISTS (SELECT 1 FROM json_array_elements(p_detalles) j
            WHERE NOT ((j.value->>'item')::integer = ANY(v_items_bloqueados))
              AND (NULLIF((j.value->>'id_balon')::integer, 0) IS NOT NULL
                   OR COALESCE((j.value->>'no_mueve_kardex')::boolean, false))) THEN
            RAISE EXCEPTION 'La corrección de productos no puede crear una salida de balón ni omitir el kardex';
        END IF;
    END IF;

    IF v_dependencias AND (
        (p_id_cliente IS NOT NULL AND p_id_cliente IS DISTINCT FROM (v_antes->'registro'->>'id_cliente')::integer)
        OR (p_id_almacen IS NOT NULL AND p_id_almacen IS DISTINCT FROM v_id_almacen_actual)) THEN
        RAISE EXCEPTION 'La venta tiene balones, préstamos, recargas u órdenes vinculadas; la corrección conserva el cliente y el almacén';
    END IF;
    IF p_detalles IS NOT NULL THEN
        IF json_typeof(p_detalles) <> 'array' OR json_array_length(p_detalles) = 0 THEN
            RAISE EXCEPTION 'Debe registrar al menos un detalle';
        END IF;
        PERFORM id FROM pro_producto WHERE id IN (SELECT (value->>'id_producto')::integer FROM json_array_elements(p_detalles)) ORDER BY id FOR SHARE;
        IF EXISTS (SELECT 1 FROM json_array_elements(p_detalles) WITH ORDINALITY j(value,ordinality)
            GROUP BY COALESCE(NULLIF((j.value->>'item')::integer,0),j.ordinality::integer) HAVING count(*)>1) THEN
            RAISE EXCEPTION 'Los ítems del detalle no pueden estar duplicados';
        END IF;
        IF EXISTS (SELECT 1 FROM json_array_elements(p_detalles) j
            LEFT JOIN pro_producto p ON p.id = (j.value->>'id_producto')::integer AND p.estado = 1
            WHERE p.id IS NULL OR (j.value->>'cantidad')::numeric <= 0
                OR COALESCE((j.value->>'precio_unitario')::numeric, -1) < 0
                OR COALESCE((j.value->>'descuento')::numeric, 0) < 0
                OR COALESCE((j.value->>'porcentaje_igv')::numeric, 18) NOT BETWEEN 0 AND 100
                OR COALESCE((j.value->>'descuento')::numeric, 0) > (j.value->>'cantidad')::numeric * (j.value->>'precio_unitario')::numeric) THEN
            RAISE EXCEPTION 'Detalle inválido: producto inactivo, cantidad, precio o descuento incorrectos';
        END IF;
        IF NOT v_dependencias AND EXISTS (SELECT 1 FROM json_array_elements(p_detalles) j
            WHERE NULLIF((j.value->>'id_balon')::integer, 0) IS NOT NULL
               OR COALESCE((j.value->>'no_mueve_kardex')::boolean, false)) THEN
            RAISE EXCEPTION 'La corrección de productos no puede crear una salida de balón ni omitir el kardex';
        END IF;
        IF EXISTS (SELECT 1 FROM json_array_elements(p_detalles) WITH ORDINALITY j(value,ordinality)
            JOIN ven_comprobante_detalle d ON d.id_comprobante=p_id AND d.estado=1
                AND d.item=COALESCE(NULLIF((j.value->>'item')::integer,0),j.ordinality::integer)
            WHERE COALESCE(d.descripcion,'') ~* 'garant[ií]a' AND
                jsonb_build_array(d.precio_unitario,COALESCE(d.descuento,0),d.porcentaje_igv,d.id_afectacion_igv)
                IS DISTINCT FROM jsonb_build_array((j.value->>'precio_unitario')::numeric,
                    COALESCE((j.value->>'descuento')::numeric,0),COALESCE((j.value->>'porcentaje_igv')::numeric,18),
                    NULLIF((j.value->>'id_afectacion_igv')::integer,0))) THEN
            RAISE EXCEPTION 'Los importes de garantía deben corregirse desde el módulo de garantías';
        END IF;
    END IF;
    IF fin_cuenta_documento_tiene_pagos(p_id,NULL) AND (
        p_cuotas IS NOT NULL OR p_id_condicion_pago IS NOT NULL OR p_id_moneda IS NOT NULL
        OR (p_id_cliente IS NOT NULL AND p_id_cliente IS DISTINCT FROM (v_antes->'registro'->>'id_cliente')::integer)) THEN
        RAISE EXCEPTION 'La cuenta por cobrar tiene pagos; no se pueden reasignar cliente, moneda, condición o cuotas desde la corrección';
    END IF;

    IF p_id_cliente IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM cli_clientes WHERE id = p_id_cliente AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'El cliente indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    v_es_nota_credito := (v_codigo_tipo = '07');
    v_mueve_stock := (v_codigo_tipo IN ('01', '03', '07', 'NV', 'VSD'));
    v_id_almacen_nuevo := COALESCE(p_id_almacen, v_id_almacen_actual);
    v_fecha := COALESCE(p_fecha, v_fecha);
    v_id_tipo_venta := COALESCE(p_id_tipo_venta, v_id_tipo_venta);

    IF p_detalles IS NOT NULL THEN
        IF json_typeof(p_detalles) <> 'array' OR json_array_length(p_detalles) = 0 THEN
            RETURN json_build_object('error', 'Debe registrar al menos un detalle', 'registro', NULL);
        END IF;

        v_recalcular := TRUE;

        FOR v_detalle IN SELECT value FROM json_array_elements(p_detalles)
        LOOP
            v_id_producto := NULLIF((v_detalle->>'id_producto')::INTEGER, 0);
            v_cantidad := COALESCE((v_detalle->>'cantidad')::NUMERIC, 0);
            v_precio_unitario := COALESCE((v_detalle->>'precio_unitario')::NUMERIC, 0);
            v_descuento_linea := COALESCE((v_detalle->>'descuento')::NUMERIC, 0);
            v_porcentaje_igv := COALESCE((v_detalle->>'porcentaje_igv')::NUMERIC, 18);

            IF v_id_producto IS NULL OR v_cantidad <= 0 THEN
                RETURN json_build_object('error', 'Detalle inválido: producto y cantidad son obligatorios', 'registro', NULL);
            END IF;

            SELECT
                REGEXP_REPLACE(UPPER(TRIM(COALESCE(um.nombre, ''))), '\.+$', ''),
                COALESCE(p.es_gas, FALSE)
            INTO v_nombre_unidad, v_es_gas
            FROM pro_producto p
            LEFT JOIN gen_lista_opciones um ON um.id = p.id_unidad_medida
            WHERE p.id = v_id_producto;

            IF NOT COALESCE(v_es_gas, FALSE)
               AND v_nombre_unidad IN ('UNID', 'NIU', 'UND', 'UNI', 'UNIDAD', 'UNIDADES', 'PZ', 'PZA', 'PIEZA', 'PIEZAS')
               AND v_cantidad <> TRUNC(v_cantidad)
            THEN
                RETURN json_build_object(
                    'error',
                    'La cantidad de ' || COALESCE(pro_etiqueta_producto(v_id_producto), '#' || v_id_producto)
                        || ' debe ser entera (unidad de medida UNID)',
                    'registro',
                    NULL
                );
            END IF;

            v_importe_linea := ROUND((v_cantidad * v_precio_unitario) - v_descuento_linea, 4);

            SELECT lo.descripcion INTO v_codigo_afectacion
            FROM gen_lista_opciones lo
            WHERE lo.id = NULLIF((v_detalle->>'id_afectacion_igv')::INTEGER, 0);

            IF v_codigo_afectacion = '10' THEN
                v_valor_linea := ROUND(v_importe_linea / (1 + v_porcentaje_igv / 100), 4);
                v_impuesto_linea := ROUND(v_importe_linea - v_valor_linea, 4);
            ELSE
                v_valor_linea := v_importe_linea;
                v_impuesto_linea := 0;
                IF v_codigo_afectacion = '20' THEN
                    v_exonerado_total := v_exonerado_total + v_valor_linea;
                END IF;
            END IF;

            v_descuento_total := v_descuento_total + v_descuento_linea;
            v_valor_venta_total := v_valor_venta_total + v_valor_linea;
            v_igv_total := v_igv_total + v_impuesto_linea;
            v_sub_total := v_sub_total + v_importe_linea;
            v_total_importe := v_total_importe + v_importe_linea;
        END LOOP;
    END IF;

    IF v_mueve_stock AND (p_detalles IS NOT NULL OR p_id_almacen IS NOT NULL) THEN
        IF EXISTS (
            SELECT 1
            FROM ven_comprobante_detalle d
            INNER JOIN pro_producto p ON p.id = d.id_producto
            WHERE d.id_comprobante = p_id
              AND d.estado = 1
              AND ven_producto_mueve_kardex_venta(p.id, d.descripcion)
        ) OR (
            p_detalles IS NOT NULL
            AND EXISTS (
                SELECT 1
                FROM json_array_elements(p_detalles) j
                INNER JOIN pro_producto p ON p.id = (j.value->>'id_producto')::INTEGER
                WHERE ven_producto_mueve_kardex_venta(p.id, j.value->>'descripcion')
            )
        ) THEN
            IF v_id_almacen_nuevo IS NULL THEN
                RETURN json_build_object(
                    'error',
                    'Debe indicar el almacén para ajustar stock de los productos',
                    'registro',
                    NULL
                );
            END IF;

            IF NOT EXISTS (
                SELECT 1 FROM gen_almacen WHERE id = v_id_almacen_nuevo AND estado = 1
            ) THEN
                RETURN json_build_object('error', 'El almacén indicado no existe o está inactivo', 'registro', NULL);
            END IF;

            SELECT lo.id INTO v_id_tipo_mov_salida
            FROM gen_lista_opciones lo
            INNER JOIN gen_lista l ON lo.id_lista = l.id
            WHERE l.nombre = 'TipoMovInv' AND lo.nombre = 'SALIDA' AND lo.estado = 1
            LIMIT 1;

            SELECT lo.id INTO v_id_tipo_mov_ingreso
            FROM gen_lista_opciones lo
            INNER JOIN gen_lista l ON lo.id_lista = l.id
            WHERE l.nombre = 'TipoMovInv' AND lo.nombre = 'INGRESO' AND lo.estado = 1
            LIMIT 1;

            IF v_id_tipo_mov_salida IS NULL OR v_id_tipo_mov_ingreso IS NULL THEN
                RETURN json_build_object(
                    'error',
                    'No se encontraron tipos de movimiento SALIDA/INGRESO',
                    'registro',
                    NULL
                );
            END IF;

            SELECT lo.nombre INTO v_nombre_tipo_venta
            FROM gen_lista_opciones lo
            WHERE lo.id = v_id_tipo_venta;

            IF p_detalles IS NULL THEN
                IF v_id_almacen_actual IS DISTINCT FROM v_id_almacen_nuevo THEN
                    FOR v_id_producto, v_qty_antigua IN
                        SELECT d.id_producto, SUM(d.cantidad)
                        FROM ven_comprobante_detalle d
                        INNER JOIN pro_producto p ON p.id = d.id_producto
                        WHERE d.id_comprobante = p_id
                          AND d.estado = 1
                          AND ven_producto_mueve_kardex_venta(p.id, d.descripcion)
                        GROUP BY d.id_producto
                    LOOP
                        IF v_es_nota_credito THEN
                            v_id_tipo_mov_aplicar := v_id_tipo_mov_salida;
                        ELSE
                            v_id_tipo_mov_aplicar := v_id_tipo_mov_ingreso;
                        END IF;

                        v_mov_result := inv_registrar_movimiento(
                            'PRODUCTO',
                            CASE WHEN v_es_nota_credito THEN 'SALIDA' ELSE 'INGRESO' END,
                            v_fecha,
                            v_id_producto,
                            NULL,
                            v_qty_antigua,
                            v_id_almacen_actual,
                            NULL,
                            NULL,
                            ven_resolver_tipo_documento_ref(v_codigo_tipo, v_nombre_tipo_venta),
                            p_id,
                            format('Cambio almacén %s-%s (revertir)', v_serie, v_numero),
                            p_id_usuario_auditoria,
                            NULL,
                            NULL,
                            TRUE
                        );
                        IF v_mov_result->>'error' IS NOT NULL THEN
                            RAISE EXCEPTION '%', v_mov_result->>'error';
                        END IF;

                        IF v_es_nota_credito THEN
                            v_id_tipo_mov_aplicar := v_id_tipo_mov_ingreso;
                        ELSE
                            SELECT COALESCE(s.stock, 0)
                            INTO v_stock_disponible
                            FROM pro_stock s
                            WHERE s.id_almacen = v_id_almacen_nuevo
                              AND s.id_producto = v_id_producto
                              AND s.estado = 1;

                            IF COALESCE(v_stock_disponible, 0) < v_qty_antigua THEN
                                RAISE EXCEPTION '%', format(
                                        'Stock insuficiente del producto %s en el almacén (disponible: %s, solicitado: %s)',
                                        COALESCE(pro_etiqueta_producto(v_id_producto), '#' || v_id_producto),
                                        COALESCE(v_stock_disponible, 0),
                                        v_qty_antigua
                                    );
                            END IF;
                            v_id_tipo_mov_aplicar := v_id_tipo_mov_salida;
                        END IF;

                        v_mov_result := inv_registrar_movimiento(
                            'PRODUCTO',
                            CASE WHEN v_es_nota_credito THEN 'INGRESO' ELSE 'SALIDA' END,
                            v_fecha,
                            v_id_producto,
                            NULL,
                            v_qty_antigua,
                            v_id_almacen_nuevo,
                            NULL,
                            NULL,
                            ven_resolver_tipo_documento_ref(v_codigo_tipo, v_nombre_tipo_venta),
                            p_id,
                            format('Cambio almacén %s-%s (aplicar)', v_serie, v_numero),
                            p_id_usuario_auditoria,
                            NULL,
                            NULL,
                            TRUE
                        );
                        IF v_mov_result->>'error' IS NOT NULL THEN
                            RAISE EXCEPTION '%', v_mov_result->>'error';
                        END IF;
                    END LOOP;
                END IF;
            ELSIF v_id_almacen_actual IS DISTINCT FROM v_id_almacen_nuevo THEN
                FOR v_id_producto, v_qty_antigua IN
                    SELECT d.id_producto, SUM(d.cantidad)
                    FROM ven_comprobante_detalle d
                    INNER JOIN pro_producto p ON p.id = d.id_producto
                    WHERE d.id_comprobante = p_id
                      AND d.estado = 1
                      AND ven_producto_mueve_kardex_venta(p.id, d.descripcion)
                    GROUP BY d.id_producto
                LOOP
                    IF v_es_nota_credito THEN
                        v_id_tipo_mov_aplicar := v_id_tipo_mov_salida;
                    ELSE
                        v_id_tipo_mov_aplicar := v_id_tipo_mov_ingreso;
                    END IF;

                    v_mov_result := inv_registrar_movimiento(
                        'PRODUCTO',
                        CASE WHEN v_es_nota_credito THEN 'SALIDA' ELSE 'INGRESO' END,
                        v_fecha,
                        v_id_producto,
                        NULL,
                        v_qty_antigua,
                        v_id_almacen_actual,
                        NULL,
                        NULL,
                        ven_resolver_tipo_documento_ref(v_codigo_tipo, v_nombre_tipo_venta),
                        p_id,
                        format('Cambio almacén %s-%s (revertir)', v_serie, v_numero),
                        p_id_usuario_auditoria,
                        NULL,
                        NULL,
                        TRUE
                    );
                    IF v_mov_result->>'error' IS NOT NULL THEN
                        RAISE EXCEPTION '%', v_mov_result->>'error';
                    END IF;
                END LOOP;

                FOR v_id_producto, v_qty_nueva IN
                    SELECT
                        (value->>'id_producto')::INTEGER,
                        SUM(COALESCE((value->>'cantidad')::NUMERIC, 0))
                    FROM json_array_elements(p_detalles)
                    GROUP BY (value->>'id_producto')::INTEGER
                LOOP
                    IF NOT ven_producto_mueve_kardex_venta(v_id_producto, NULL) THEN
                        CONTINUE;
                    END IF;

                    IF v_es_nota_credito THEN
                        v_id_tipo_mov_aplicar := v_id_tipo_mov_ingreso;
                    ELSE
                        SELECT COALESCE(s.stock, 0)
                        INTO v_stock_disponible
                        FROM pro_stock s
                        WHERE s.id_almacen = v_id_almacen_nuevo
                          AND s.id_producto = v_id_producto
                          AND s.estado = 1;

                        IF COALESCE(v_stock_disponible, 0) < v_qty_nueva THEN
                            RAISE EXCEPTION '%', format(
                                    'Stock insuficiente del producto %s en el almacén (disponible: %s, solicitado: %s)',
                                    COALESCE(pro_etiqueta_producto(v_id_producto), '#' || v_id_producto),
                                    COALESCE(v_stock_disponible, 0),
                                    v_qty_nueva
                                );
                        END IF;
                        v_id_tipo_mov_aplicar := v_id_tipo_mov_salida;
                    END IF;

                    v_mov_result := inv_registrar_movimiento(
                        'PRODUCTO',
                        CASE WHEN v_es_nota_credito THEN 'INGRESO' ELSE 'SALIDA' END,
                        v_fecha,
                        v_id_producto,
                        NULL,
                        v_qty_nueva,
                        v_id_almacen_nuevo,
                        NULL,
                        NULL,
                        ven_resolver_tipo_documento_ref(v_codigo_tipo, v_nombre_tipo_venta),
                        p_id,
                        format('Ajuste edición %s-%s', v_serie, v_numero),
                        p_id_usuario_auditoria,
                        NULL,
                        NULL,
                        TRUE
                    );
                    IF v_mov_result->>'error' IS NOT NULL THEN
                        RAISE EXCEPTION '%', v_mov_result->>'error';
                    END IF;
                END LOOP;
            ELSE
                FOR v_id_producto, v_qty_antigua, v_qty_nueva IN
                    SELECT
                        COALESCE(o.id_producto, n.id_producto),
                        COALESCE(o.cantidad, 0),
                        COALESCE(n.cantidad, 0)
                    FROM (
                        SELECT d.id_producto, SUM(d.cantidad) AS cantidad
                        FROM ven_comprobante_detalle d
                        INNER JOIN pro_producto p ON p.id = d.id_producto
                        WHERE d.id_comprobante = p_id
                          AND d.estado = 1
                          AND ven_producto_mueve_kardex_venta(p.id, d.descripcion)
                        GROUP BY d.id_producto
                    ) o
                    FULL OUTER JOIN (
                        SELECT
                            (value->>'id_producto')::INTEGER AS id_producto,
                            SUM(COALESCE((value->>'cantidad')::NUMERIC, 0)) AS cantidad
                        FROM json_array_elements(p_detalles)
                        GROUP BY (value->>'id_producto')::INTEGER
                    ) n ON n.id_producto = o.id_producto
                    INNER JOIN pro_producto p ON p.id = COALESCE(o.id_producto, n.id_producto)
                    WHERE ven_producto_mueve_kardex_venta(p.id, NULL)
                LOOP
                    v_delta_stock := v_qty_nueva - v_qty_antigua;
                    IF v_delta_stock = 0 THEN
                        CONTINUE;
                    END IF;

                    IF v_es_nota_credito THEN
                        IF v_delta_stock > 0 THEN
                            v_id_tipo_mov_aplicar := v_id_tipo_mov_ingreso;
                            v_cantidad_aplicar := v_delta_stock;
                        ELSE
                            v_id_tipo_mov_aplicar := v_id_tipo_mov_salida;
                            v_cantidad_aplicar := ABS(v_delta_stock);
                        END IF;
                    ELSE
                        IF v_delta_stock > 0 THEN
                            SELECT COALESCE(s.stock, 0)
                            INTO v_stock_disponible
                            FROM pro_stock s
                            WHERE s.id_almacen = v_id_almacen_nuevo
                              AND s.id_producto = v_id_producto
                              AND s.estado = 1;

                            IF COALESCE(v_stock_disponible, 0) < v_delta_stock THEN
                                RAISE EXCEPTION '%', format(
                                        'Stock insuficiente del producto %s en el almacén (disponible: %s, solicitado: %s)',
                                        COALESCE(pro_etiqueta_producto(v_id_producto), '#' || v_id_producto),
                                        COALESCE(v_stock_disponible, 0),
                                        v_delta_stock
                                    );
                            END IF;
                            v_id_tipo_mov_aplicar := v_id_tipo_mov_salida;
                            v_cantidad_aplicar := v_delta_stock;
                        ELSE
                            v_id_tipo_mov_aplicar := v_id_tipo_mov_ingreso;
                            v_cantidad_aplicar := ABS(v_delta_stock);
                        END IF;
                    END IF;

                    v_mov_result := inv_registrar_movimiento(
                        'PRODUCTO',
                        CASE WHEN v_id_tipo_mov_aplicar = v_id_tipo_mov_salida THEN 'SALIDA' ELSE 'INGRESO' END,
                        v_fecha,
                        v_id_producto,
                        NULL,
                        v_cantidad_aplicar,
                        v_id_almacen_nuevo,
                        NULL,
                        NULL,
                        ven_resolver_tipo_documento_ref(v_codigo_tipo, v_nombre_tipo_venta),
                        p_id,
                        format('Ajuste edición %s-%s', v_serie, v_numero),
                        p_id_usuario_auditoria,
                        NULL,
                        NULL,
                        TRUE
                    );
                    IF v_mov_result->>'error' IS NOT NULL THEN
                        RAISE EXCEPTION '%', v_mov_result->>'error';
                    END IF;
                END LOOP;
            END IF;
        END IF;
    END IF;

    UPDATE ven_comprobante
    SET
        fecha = COALESCE(p_fecha, fecha),
        id_cliente = COALESCE(p_id_cliente, id_cliente),
        id_tipo_operacion_sunat = COALESCE(p_id_tipo_operacion_sunat, id_tipo_operacion_sunat),
        id_comprobante_origen = COALESCE(p_id_comprobante_origen, id_comprobante_origen),
        id_motivo_nota = COALESCE(p_id_motivo_nota, id_motivo_nota),
        id_tipo_movimiento = COALESCE(p_id_tipo_movimiento, id_tipo_movimiento),
        id_tipo_venta = COALESCE(p_id_tipo_venta, id_tipo_venta),
        fecha_vencimiento = COALESCE(p_fecha_vencimiento, fecha_vencimiento),
        tipo_cambio = COALESCE(p_tipo_cambio, tipo_cambio),
        id_sucursal = COALESCE(p_id_sucursal, id_sucursal),
        id_almacen = COALESCE(p_id_almacen, id_almacen),
        id_condicion_pago = COALESCE(p_id_condicion_pago, id_condicion_pago),
        id_moneda = COALESCE(p_id_moneda, id_moneda),
        id_medio_pago = COALESCE(p_id_medio_pago, id_medio_pago),
        sub_total = CASE WHEN v_recalcular THEN v_sub_total ELSE sub_total END,
        descuento = CASE WHEN v_recalcular THEN v_descuento_total ELSE descuento END,
        valor_venta = CASE WHEN v_recalcular THEN v_valor_venta_total ELSE valor_venta END,
        igv = CASE WHEN v_recalcular THEN v_igv_total ELSE igv END,
        total_importe = CASE WHEN v_recalcular THEN v_total_importe ELSE total_importe END,
        exonerado = CASE WHEN v_recalcular THEN v_exonerado_total ELSE exonerado END,
        glosa = COALESCE(p_glosa, glosa),
        observaciones = COALESCE(p_observaciones, observaciones),
        periodo_contable = COALESCE(p_periodo_contable, periodo_contable),
        operacion = COALESCE(p_operacion, operacion),
        origen_pos = COALESCE(NULLIF(TRIM(p_origen_pos), ''), origen_pos),
        id_estado = COALESCE(p_id_estado, id_estado),
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id AND estado = 1;

    IF p_detalles IS NOT NULL THEN
        -- Las líneas vinculadas se conservan (solo se actualiza su precio); el resto se reemplaza.
        UPDATE ven_comprobante_detalle
        SET estado = 0,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_comprobante = p_id AND estado = 1
          AND NOT (item = ANY(v_items_bloqueados));
        v_item := 0;
        FOR v_detalle IN SELECT value FROM json_array_elements(p_detalles)
        LOOP
            v_item := v_item + 1;
            v_id_producto := (v_detalle->>'id_producto')::INTEGER;
            v_cantidad := COALESCE((v_detalle->>'cantidad')::NUMERIC, 0);
            v_precio_unitario := COALESCE((v_detalle->>'precio_unitario')::NUMERIC, 0);
            v_descuento_linea := COALESCE((v_detalle->>'descuento')::NUMERIC, 0);
            v_porcentaje_igv := COALESCE((v_detalle->>'porcentaje_igv')::NUMERIC, 18);
            v_importe_linea := ROUND((v_cantidad * v_precio_unitario) - v_descuento_linea, 4);

            SELECT lo.descripcion INTO v_codigo_afectacion
            FROM gen_lista_opciones lo
            WHERE lo.id = NULLIF((v_detalle->>'id_afectacion_igv')::INTEGER, 0);

            IF v_codigo_afectacion = '10' THEN
                v_valor_linea := ROUND(v_importe_linea / (1 + v_porcentaje_igv / 100), 4);
                v_impuesto_linea := ROUND(v_importe_linea - v_valor_linea, 4);
            ELSE
                v_valor_linea := v_importe_linea;
                v_impuesto_linea := 0;
            END IF;

            IF COALESCE(NULLIF((v_detalle->>'item')::integer, 0), v_item) = ANY(v_items_bloqueados) THEN
                UPDATE ven_comprobante_detalle SET
                    precio_unitario = v_precio_unitario, descuento = v_descuento_linea,
                    valor_venta = v_valor_linea, porcentaje_igv = v_porcentaje_igv,
                    id_afectacion_igv = NULLIF((v_detalle->>'id_afectacion_igv')::integer, 0),
                    impuesto = v_impuesto_linea, importe = v_importe_linea,
                    id_usuario_modificacion = p_id_usuario_auditoria, fecha_modificacion = now()
                WHERE id_comprobante = p_id AND estado = 1
                  AND item = COALESCE(NULLIF((v_detalle->>'item')::integer, 0), v_item);
                CONTINUE;
            END IF;
            INSERT INTO ven_comprobante_detalle (
                id_comprobante, item, id_producto, descripcion, id_unidad_medida,
                cantidad, precio_unitario, descuento, valor_venta, porcentaje_igv,
                id_afectacion_igv, impuesto, importe,
                id_balon, capacidad_cilindro, id_estado_cilindro,
                id_usuario_creacion, id_usuario_modificacion
            )
            VALUES (
                p_id,
                COALESCE(NULLIF((v_detalle->>'item')::INTEGER, 0), v_item),
                v_id_producto,
                NULLIF(v_detalle->>'descripcion', ''),
                NULLIF((v_detalle->>'id_unidad_medida')::INTEGER, 0),
                v_cantidad,
                v_precio_unitario,
                v_descuento_linea,
                v_valor_linea,
                v_porcentaje_igv,
                NULLIF((v_detalle->>'id_afectacion_igv')::INTEGER, 0),
                v_impuesto_linea,
                v_importe_linea,
                NULLIF((v_detalle->>'id_balon')::INTEGER, 0),
                NULLIF((v_detalle->>'capacidad_cilindro')::NUMERIC, 0),
                NULLIF((v_detalle->>'id_estado_cilindro')::INTEGER, 0),
                p_id_usuario_auditoria,
                p_id_usuario_auditoria
            );
        END LOOP;
    END IF;

    IF p_cuotas IS NOT NULL THEN
        SELECT lo.id INTO v_id_estado_cuota
        FROM gen_lista_opciones lo
        INNER JOIN gen_lista l ON lo.id_lista = l.id
        WHERE l.nombre = 'EstadoCuota' AND lo.nombre = 'PENDIENTE' AND lo.estado = 1
        LIMIT 1;

        UPDATE ven_cuotas
        SET estado = 0,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_comprobante = p_id AND estado = 1;

        IF json_typeof(p_cuotas) = 'array' THEN
            FOR v_cuota IN SELECT value FROM json_array_elements(p_cuotas)
            LOOP
                v_numero_cuota := COALESCE((v_cuota->>'numero_cuota')::INTEGER, 0);
                IF v_numero_cuota <= 0 THEN
                    CONTINUE;
                END IF;

                INSERT INTO ven_cuotas (
                    id_comprobante, numero_cuota, fecha_vencimiento, monto,
                    monto_pagado, id_estado,
                    id_usuario_creacion, id_usuario_modificacion
                )
                VALUES (
                    p_id,
                    v_numero_cuota,
                    (v_cuota->>'fecha_vencimiento')::DATE,
                    COALESCE((v_cuota->>'monto')::NUMERIC, 0),
                    COALESCE((v_cuota->>'monto_pagado')::NUMERIC, 0),
                    COALESCE(NULLIF((v_cuota->>'id_estado')::INTEGER, 0), v_id_estado_cuota),
                    p_id_usuario_auditoria,
                    p_id_usuario_auditoria
                );
            END LOOP;
        END IF;
    END IF;

    -- ---- Caja ----
    -- La caja del día no guarda copia de la venta: suma en vivo sus líneas de cobro
    -- (ven_comprobante_pago) o, si no tiene, el total de la cabecera. Si cambia el
    -- importe, la fecha o la sucursal, el arqueo de la(s) caja(s) afectada(s) cambia:
    -- no se permite si alguna ya está cerrada, y las líneas de cobro se ajustan al total.
    v_total_anterior := ROUND(COALESCE((v_antes->'registro'->>'total_importe')::NUMERIC, 0), 4);
    -- La caja de una venta es la de su fecha de venta (fecha_venta), o la de emisión si no tiene.
    v_fecha_anterior := COALESCE(
        (v_antes->'registro'->>'fecha_caja')::DATE,
        (v_antes->'registro'->>'fecha_venta')::DATE,
        (v_antes->'registro'->>'fecha')::DATE
    );
    v_id_sucursal_anterior := NULLIF(v_antes->'registro'->>'id_sucursal', '')::INTEGER;
    SELECT ROUND(COALESCE(c.total_importe, 0), 4), COALESCE(c.fecha_venta, c.fecha), c.id_sucursal
    INTO v_total_nuevo, v_fecha, v_id_sucursal_nueva
    FROM ven_comprobante c WHERE c.id = p_id;

    IF v_total_nuevo IS DISTINCT FROM v_total_anterior
       OR v_fecha IS DISTINCT FROM v_fecha_anterior
       OR v_id_sucursal_nueva IS DISTINCT FROM v_id_sucursal_anterior
       OR p_pagos IS NOT NULL THEN

        -- Solo el efectivo (antes o después de la corrección) exige que las cajas no estén cerradas;
        -- sin efectivo se corrige igual y se recalcula el arqueo de las cajas cerradas al final.
        SELECT EXISTS (
            SELECT 1 FROM ven_pagos_de_comprobante(p_id) pg
            WHERE pg.id_medio_pago IS NULL OR fin_medio_pago_flag(pg.id_medio_pago, 'ES_EFECTIVO')
        ) OR (p_pagos IS NOT NULL AND json_typeof(p_pagos) = 'array' AND EXISTS (
            SELECT 1 FROM json_array_elements(p_pagos) j
            WHERE NULLIF(j.value->>'idMedioPago', '') IS NULL
               OR fin_medio_pago_flag((j.value->>'idMedioPago')::INTEGER, 'ES_EFECTIVO')
        ))
        INTO v_afecta_caja;

        IF v_afecta_caja THEN
            FOR v_fecha_caja, v_id_sucursal_caja IN
                SELECT DISTINCT f.fecha, f.id_sucursal
                FROM (VALUES (v_fecha_anterior, v_id_sucursal_anterior), (v_fecha, v_id_sucursal_nueva)) f(fecha, id_sucursal)
                WHERE f.fecha IS NOT NULL
            LOOP
                IF EXISTS (
                    SELECT 1
                    FROM fin_caja_sesion s
                    INNER JOIN gen_lista_opciones est ON est.id = s.id_estado
                    WHERE s.estado = 1
                      AND s.fecha = v_fecha_caja
                      AND COALESCE(s.id_sucursal, 0) = COALESCE(v_id_sucursal_caja, 0)
                      AND UPPER(est.nombre) = 'CERRADA'
                ) THEN
                    RAISE EXCEPTION 'La caja del % ya está cerrada y esta corrección cambia su arqueo (total % → %). Reabra la caja de esa fecha para corregir la venta',
                        to_char(v_fecha_caja, 'DD/MM/YYYY'),
                        gen_formato_cantidad(v_total_anterior),
                        gen_formato_cantidad(v_total_nuevo);
                END IF;
            END LOOP;
        END IF;

        -- Sin pagos explícitos: un cobro de un solo medio sigue al nuevo total;
        -- con varios medios hay que indicar cómo se reparte.
        IF p_pagos IS NULL AND v_total_nuevo IS DISTINCT FROM v_total_anterior THEN
            SELECT COUNT(*) INTO v_lineas_pago
            FROM ven_comprobante_pago WHERE id_comprobante = p_id AND estado = 1;

            IF v_lineas_pago = 1 THEN
                IF v_total_nuevo > 0 THEN
                    UPDATE ven_comprobante_pago
                    SET monto = v_total_nuevo,
                        id_usuario_modificacion = p_id_usuario_auditoria,
                        fecha_modificacion = NOW()
                    WHERE id_comprobante = p_id AND estado = 1;
                ELSE
                    DELETE FROM ven_comprobante_pago WHERE id_comprobante = p_id;
                END IF;
            ELSIF v_lineas_pago > 1 THEN
                RAISE EXCEPTION 'La venta se cobró con varios medios de pago y el total cambia de % a %. Indique cómo se reparte el nuevo total entre los medios de pago',
                    gen_formato_cantidad(v_total_anterior),
                    gen_formato_cantidad(v_total_nuevo)
                    USING ERRCODE = '22023';
            END IF;
        END IF;
    END IF;

    IF NOT v_es_nota_credito THEN
        PERFORM ven_sincronizar_cxc_venta(p_id, p_id_usuario_auditoria);
    END IF;

    v_err_pagos := ven_sincronizar_pagos_comprobante(p_id, p_pagos, p_id_usuario_auditoria);
    IF v_err_pagos IS NOT NULL THEN
        RAISE EXCEPTION '%', v_err_pagos USING ERRCODE = '22023';
    END IF;

    IF v_afecta_caja IS NOT NULL AND NOT v_afecta_caja THEN
        FOR v_fecha_caja, v_id_sucursal_caja IN
            SELECT DISTINCT f.fecha, f.id_sucursal
            FROM (VALUES (v_fecha_anterior, v_id_sucursal_anterior), (v_fecha, v_id_sucursal_nueva)) f(fecha, id_sucursal)
            WHERE f.fecha IS NOT NULL
        LOOP
            PERFORM fin_caja_refrescar_cerrada(
                v_fecha_caja, v_id_sucursal_caja, v_total_nuevo,
                'Se corrigió ' || ven_describir_comprobante(p_id) || CASE
                    WHEN v_total_nuevo IS DISTINCT FROM v_total_anterior THEN format(
                        ' · total S/ %s → S/ %s',
                        to_char(v_total_anterior, 'FM999999990.00'),
                        to_char(v_total_nuevo, 'FM999999990.00')
                    )
                    ELSE ''
                END,
                p_id_usuario_auditoria
            );
        END LOOP;
    END IF;

    IF v_edicion_segura THEN
        INSERT INTO ven_vsd_operacion(id_comprobante, tipo, motivo, datos, anterior, posterior, id_usuario)
        VALUES (p_id, 'CORRECCION', btrim(p_motivo_correccion),
            jsonb_build_object('version', p_version_esperada), v_antes,
            ven_obtener_comprobante(p_id)::jsonb, p_id_usuario_auditoria);
    END IF;
    RETURN ven_obtener_comprobante(p_id);
END;
$function$;


-- ==== funciones/ventas/ven_eliminar_comprobante.sql ====
-- Elimina (lógicamente) comprobante
DROP FUNCTION IF EXISTS public.ven_eliminar_comprobante (p_id integer, p_id_usuario_auditoria integer);

CREATE OR REPLACE FUNCTION public.ven_eliminar_comprobante (
  p_id integer,
  p_id_usuario_auditoria integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_estado_sunat VARCHAR;
    v_rev JSON;
    v_anul JSON;
    v_serie VARCHAR;
    v_numero VARCHAR;
    v_os_id INTEGER;
    v_id_almacen_venta INTEGER;
    -- Boleta/factura emitida desde una venta sin documento (VSD/NV) vigente
    v_id_vsd INTEGER;
    v_ref_vsd VARCHAR;
    v_tipo_doc_actual VARCHAR;
    v_tipo_doc_vsd VARCHAR;
    v_id_tipo_doc_actual INTEGER;
    v_id_tipo_doc_vsd INTEGER;
    v_fecha_creacion ven_comprobante.fecha_creacion%TYPE;
    v_cuentas_devueltas INTEGER := 0;
BEGIN
    SET TIME ZONE 'America/Lima';

    PERFORM 1 FROM ven_comprobante WHERE id = p_id AND estado = 1 FOR UPDATE;
    IF NOT FOUND THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id);
    END IF;

    -- [devoluciones] Con devoluciones vigentes no se elimina: primero se anulan.
    IF ven_devoluciones_vigentes(p_id) IS NOT NULL THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id, 'error',
            format('La venta tiene devoluciones vigentes (%s): anúlalas antes de eliminarla', ven_devoluciones_vigentes(p_id)));
    END IF;
    -- [/devoluciones]

    IF EXISTS (SELECT 1 FROM ven_vsd_operacion WHERE id_comprobante=p_id AND tipo='CAMBIO_BALON' AND datos->>'tipoOperacion'='CAMBIO') THEN
        RAISE EXCEPTION 'La venta tiene cambios físicos registrados. No se puede eliminar ni restaurar automáticamente su inventario original';
    END IF;

    SELECT es.nombre, c.serie, c.numero, c.id_almacen
    INTO v_estado_sunat, v_serie, v_numero, v_id_almacen_venta
    FROM ven_comprobante c
    LEFT JOIN gen_lista_opciones es ON c.id_estado_sunat = es.id
    WHERE c.id = p_id AND c.estado = 1;

    IF v_estado_sunat IN ('ACEPTADO', 'BAJA') THEN
        RETURN json_build_object(
            'eliminado', FALSE,
            'id', p_id,
            'error', 'No se puede eliminar un comprobante ya aceptado por SUNAT. Use nota de crédito o comunicación de baja.'
        );
    END IF;

    IF EXISTS (
        SELECT 1
        FROM ven_comprobante
        WHERE id_comprobante_origen = p_id
          AND estado = 1
    ) THEN
        RETURN json_build_object(
            'eliminado', FALSE,
            'id', p_id,
            'error', 'No se puede eliminar el comprobante porque tiene documentos derivados (boleta/factura/nota)'
        );
    END IF;

    IF EXISTS (
        SELECT 1
        FROM doc_salida d
        JOIN age_actividad a ON a.id_doc_salida = d.id AND a.estado = 1
        JOIN gen_lista_opciones ta ON ta.id = a.id_tipo_actividad
        LEFT JOIN gen_lista_opciones ea ON ea.id = a.id_estado_actividad
        WHERE d.id_venta = p_id
          AND d.estado = 1
          AND UPPER(TRIM(ta.nombre)) = 'REPARTO'
          AND UPPER(TRIM(COALESCE(ea.nombre, ''))) = 'REALIZADA'
    ) THEN
        RETURN json_build_object(
            'eliminado', FALSE,
            'id', p_id,
            'error',
            'La entrega de esta venta ya fue realizada y los cilindros están en poder del cliente; '
            || 'no se puede anular. Emite una nota de crédito y registra la devolución.'
        );
    END IF;

    -- Boleta/factura emitida desde una VSD/NV que sigue vigente: al convertir,
    -- ven_crear_comprobante pasó a este comprobante la cuenta por cobrar y los
    -- movimientos de inventario de la VSD. Eliminarlo no deshace la venta (la
    -- VSD sigue viva), así que esos efectos vuelven a la VSD en vez de darse de
    -- baja: la cuenta queda activa y el kardex/cilindros siguen con el cliente.
    SELECT
        co.id,
        co.serie || '-' || co.numero,
        ven_resolver_tipo_documento_ref(tc.descripcion, COALESCE(tv.nombre, 'VENTA')),
        ven_resolver_tipo_documento_ref(tco.descripcion, COALESCE(tv.nombre, 'VENTA')),
        c.fecha_creacion
    INTO v_id_vsd, v_ref_vsd, v_tipo_doc_actual, v_tipo_doc_vsd, v_fecha_creacion
    FROM ven_comprobante c
    JOIN gen_lista_opciones tc ON tc.id = c.id_tipo_comprobante
    LEFT JOIN gen_lista_opciones tv ON tv.id = c.id_tipo_venta
    JOIN ven_comprobante co ON co.id = c.id_comprobante_origen AND co.estado = 1
    JOIN gen_lista_opciones tco ON tco.id = co.id_tipo_comprobante
    WHERE c.id = p_id
      AND tc.descripcion IN ('01', '03')
      AND UPPER(COALESCE(tco.descripcion, '')) IN ('NV', 'VSD');

    IF v_id_vsd IS NOT NULL THEN
        PERFORM 1 FROM ven_comprobante WHERE id = v_id_vsd FOR UPDATE;

        -- Cabecera y cuotas (si es plan) vuelven a apuntar a la VSD, con sus pagos.
        UPDATE fin_cuenta
        SET id_comprobante_venta = v_id_vsd,
            numero_comprobante = v_ref_vsd,
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_comprobante_venta = p_id
          AND estado = 1;
        GET DIAGNOSTICS v_cuentas_devueltas = ROW_COUNT;

        SELECT lo.id INTO v_id_tipo_doc_actual
        FROM gen_lista_opciones lo
        JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'TipoDocumentoRef' AND lo.nombre = v_tipo_doc_actual AND lo.estado = 1
        LIMIT 1;

        SELECT lo.id INTO v_id_tipo_doc_vsd
        FROM gen_lista_opciones lo
        JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'TipoDocumentoRef' AND lo.nombre = v_tipo_doc_vsd AND lo.estado = 1
        LIMIT 1;

        IF v_id_tipo_doc_actual IS NULL OR v_id_tipo_doc_vsd IS NULL THEN
            RAISE EXCEPTION 'Tipo de documento de inventario no configurado (% / %)', v_tipo_doc_actual, v_tipo_doc_vsd;
        END IF;

        -- Solo los movimientos que nacieron con la VSD (creados antes que este
        -- comprobante). Los ajustes de la conversión y lo propio de este
        -- comprobante se revierten abajo con ven_revertir_efectos_comprobante.
        UPDATE inv_movimiento
        SET id_documento_origen = v_id_vsd,
            id_tipo_documento_origen = v_id_tipo_doc_vsd,
            glosa = LEFT(format(
                'Salida por venta %s (vuelve de %s-%s eliminada)',
                v_ref_vsd, COALESCE(v_serie, ''), COALESCE(v_numero, p_id::text)
            ), 300),
            id_usuario_modificacion = p_id_usuario_auditoria,
            fecha_modificacion = NOW()
        WHERE id_tipo_documento_origen = v_id_tipo_doc_actual
          AND id_documento_origen = p_id
          AND estado = 1
          AND fecha_creacion < v_fecha_creacion;
    END IF;

    FOR v_os_id IN
        SELECT d.id
        FROM doc_salida d
        JOIN gen_lista_opciones ec ON ec.id = d.id_estado_ciclo
        WHERE d.id_venta = p_id
          AND d.estado = 1
          AND ec.nombre <> 'ANULADA'
    LOOP
        v_anul := doc_anular_salida(
            v_os_id,
            format('Venta %s-%s anulada', COALESCE(v_serie, ''), COALESCE(v_numero, p_id::text)),
            p_id_usuario_auditoria
        );
        IF v_anul->>'error' IS NOT NULL THEN
            RAISE EXCEPTION '%', v_anul->>'error';
        END IF;

        -- doc_anular_salida registra ENTRADA_DEVOLUCION para los cilindros que
        -- ya tenían su salida con la venta. Al ELIMINAR la venta esa salida se
        -- revierte abajo (ven_revertir_efectos_comprobante), así que la entrada
        -- también se deshace para no dejarla huérfana en el historial.
        v_anul := inv_revertir_por_documento(
            'ORDEN_SALIDA', v_os_id, p_id_usuario_auditoria, NULL, 'ENTRADA_DEVOLUCION', 'BALON'
        );
        IF v_anul->>'error' IS NOT NULL THEN
            RAISE EXCEPTION '%', v_anul->>'error';
        END IF;
    END LOOP;

    UPDATE bal_balon b
    SET id_estado_balon = lo_disp.id,
        id_almacen = COALESCE(b.id_almacen, v_id_almacen_venta),
        id_cliente_ubicacion = NULL,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    FROM ven_comprobante_detalle d
    CROSS JOIN LATERAL (
        SELECT lo.id
        FROM gen_lista_opciones lo
        JOIN gen_lista l ON l.id = lo.id_lista
        WHERE l.nombre = 'EstadoBalon' AND UPPER(TRIM(lo.nombre)) = 'DISPONIBLE' AND lo.estado = 1
        LIMIT 1
    ) lo_disp
    CROSS JOIN gen_lista_opciones eb
    WHERE d.id_comprobante = p_id
      AND d.estado = 1
      AND d.id_balon = b.id
      AND eb.id = b.id_estado_balon
      AND b.estado = 1
      AND COALESCE(d.descripcion, '') !~* 'garant[ií]a'
      AND lo_disp.id IS NOT NULL
      AND UPPER(TRIM(eb.nombre)) IN ('PENDIENTE_ENVIO', 'EN_PODER_CLIENTE')
      -- Los cilindros que también están en la VSD vigente siguen con esa venta.
      AND NOT EXISTS (
          SELECT 1
          FROM ven_comprobante_detalle od
          WHERE v_id_vsd IS NOT NULL
            AND od.id_comprobante = v_id_vsd
            AND od.estado = 1
            AND od.id_balon = b.id
      );

    v_rev := ven_revertir_efectos_comprobante(p_id, p_id_usuario_auditoria, TRUE);
    IF COALESCE(v_rev->>'ok', 'false') <> 'true' THEN
        RAISE EXCEPTION '%', COALESCE(v_rev->>'error', 'No se pudieron revertir los efectos del comprobante');
    END IF;

    UPDATE ven_comprobante_detalle
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_comprobante = p_id AND estado = 1;

    UPDATE ven_cuotas
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_comprobante = p_id AND estado = 1;

    UPDATE ven_comprobante_pago
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id_comprobante = p_id AND estado = 1;

    UPDATE ven_comprobante
    SET estado = 0,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id AND estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('eliminado', FALSE, 'id', p_id);
    END IF;

    RETURN json_build_object(
        'eliminado', TRUE,
        'id', p_id,
        'id_comprobante_origen', v_id_vsd,
        'comprobante_origen', v_ref_vsd,
        'cuentas_devueltas', v_cuentas_devueltas
    );
EXCEPTION WHEN OTHERS THEN
    RETURN json_build_object('eliminado', FALSE, 'id', p_id, 'error', SQLERRM);
END;
$function$;


COMMIT;
