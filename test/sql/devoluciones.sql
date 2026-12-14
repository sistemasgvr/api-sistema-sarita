-- Pruebas del módulo de devoluciones. Correr SOLO contra una base de desarrollo
-- con la migración 20261211_devoluciones.sql aplicada:
--   psql "<url-dev>" -v ON_ERROR_STOP=1 -f test/sql/devoluciones.sql
-- Todo el fixture se revierte (ROLLBACK al final).
BEGIN;
CREATE TEMP TABLE dev_results(label text);
CREATE FUNCTION pg_temp.ok(condition boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF condition IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL: %', label; END IF;
  INSERT INTO dev_results VALUES (label);
END $$;

CREATE FUNCTION pg_temp.opcion(p_lista text, p_nombre text) RETURNS integer LANGUAGE sql AS $$
  SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
  WHERE l.nombre = p_lista AND lo.nombre = p_nombre AND lo.estado = 1 LIMIT 1
$$;

CREATE FUNCTION pg_temp.stock(p_almacen integer, p_producto integer) RETURNS numeric LANGUAGE sql AS $$
  SELECT COALESCE((SELECT stock FROM pro_stock WHERE id_almacen = p_almacen AND id_producto = p_producto AND estado = 1), 0)
$$;

-- Crea un comprobante (boleta aceptada o VSD) con una línea; devuelve el id.
CREATE FUNCTION pg_temp.comprobante(
  p_tipo text, p_cliente integer, p_almacen integer, p_sucursal integer,
  p_producto integer, p_cantidad numeric, p_precio numeric, p_balon integer DEFAULT NULL
) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE v_id integer; v_tipo integer; v_sunat integer;
BEGIN
  SELECT lo.id INTO v_tipo FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
   WHERE l.nombre = 'TipoComprobante' AND lo.descripcion = p_tipo LIMIT 1;
  v_sunat := pg_temp.opcion('EstadoSunat', CASE WHEN p_tipo = 'VSD' THEN 'NO_APLICA' ELSE 'ACEPTADO' END);
  INSERT INTO ven_comprobante (id_tipo_comprobante, serie, numero, id_estado_sunat, fecha, id_cliente,
    id_sucursal, id_almacen, total_importe, id_estado, estado)
  VALUES (v_tipo, CASE WHEN p_tipo = 'VSD' THEN 'VT99' ELSE 'BT99' END, (900000 + floor(random() * 99999))::text,
    v_sunat, CURRENT_DATE, p_cliente, p_sucursal, p_almacen, p_cantidad * p_precio,
    pg_temp.opcion('EstadoDocumento', 'PAGADO'), 1)
  RETURNING id INTO v_id;
  INSERT INTO ven_comprobante_detalle (id_comprobante, item, id_producto, descripcion, cantidad,
    precio_unitario, importe, id_balon, estado)
  VALUES (v_id, 1, p_producto, 'Prueba devolución', p_cantidad, p_precio, p_cantidad * p_precio, p_balon, 1);
  RETURN v_id;
END $$;

DO $$
DECLARE
  v_usuario integer; v_sucursal integer; v_almacen integer; v_cliente integer;
  v_producto integer; v_gas integer; v_balon integer; v_codigo_balon text;
  v_comp integer; v_comp2 integer; v_comp_cred integer; v_comp_bal integer; v_comp_vend integer; v_comp_post integer;
  v_det integer; v_det_bal integer; v_det_vend integer;
  v_r json; v_dev integer; v_dev2 integer; v_dev_cred integer; v_dev_bal integer; v_dev_vend integer; v_dev_ef integer; v_dev_yc integer; v_sesion_c integer; v_det_cred integer; v_dev_exc integer;
  v_stock_antes numeric; v_gas_antes numeric; v_prestamo integer; v_pd integer;
  v_cuenta integer; v_yape integer; v_cuenta_yape integer; v_efectivo integer; v_motivo integer;
  v_netas_antes numeric; v_netas_despues numeric; v_sesion integer; v_baja integer;
  v_garantia integer; v_dev_gar integer; v_comp_gas integer; v_comp_ren integer;
BEGIN
  SELECT min(id) INTO v_usuario FROM auth_usuarios WHERE estado = true;
  SELECT min(id) INTO v_sucursal FROM gen_sucursal;
  SELECT min(id) INTO v_almacen FROM gen_almacen WHERE estado = 1;
  SELECT min(id) INTO v_cliente FROM cli_clientes WHERE estado = 1;
  SELECT p.id INTO v_producto FROM pro_producto p
   WHERE p.estado = 1 AND ven_producto_mueve_kardex_venta(p.id, NULL) ORDER BY p.id LIMIT 1;
  v_yape := pg_temp.opcion('MedioPago', 'YAPE');
  v_efectivo := pg_temp.opcion('MedioPago', 'EFECTIVO');
  -- Yape exige la cuenta de la empresa que lo recibe.
  SELECT cm.id_cuenta_bancaria INTO v_cuenta_yape FROM gen_cuenta_medio_pago cm
   WHERE cm.id_medio_pago = v_yape AND cm.estado = 1 ORDER BY cm.es_predeterminada DESC, cm.id LIMIT 1;
  v_motivo := pg_temp.opcion('MotivoDevolucion', 'PRODUCTO_DEFECTUOSO');

  -- T1: esquema y catálogos ------------------------------------------------
  PERFORM pg_temp.ok(to_regclass('public.ven_devolucion') IS NOT NULL, 'T1 tabla ven_devolucion');
  PERFORM pg_temp.ok(to_regclass('public.ven_devolucion_detalle') IS NOT NULL, 'T1 tabla ven_devolucion_detalle');
  PERFORM pg_temp.ok((SELECT count(*) FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
      WHERE l.nombre = 'MotivoDevolucion' AND lo.estado = 1) = 4, 'T1 cuatro motivos');
  PERFORM pg_temp.ok(pg_temp.opcion('TipoDocumentoRef', 'DEVOLUCION_VENTA') IS NOT NULL, 'T1 TipoDocumentoRef DEVOLUCION_VENTA');
  PERFORM pg_temp.ok(pg_temp.opcion('CategoriaGasto', 'DEVOLUCION_CLIENTE') IS NOT NULL, 'T1 CategoriaGasto');
  PERFORM pg_temp.ok((SELECT NOT c.afecta_caja FROM fin_medio_pago_config c
      WHERE c.id_medio_pago = pg_temp.opcion('MedioPago', 'AJUSTE_DEVOLUCION')), 'T1 AJUSTE_DEVOLUCION no afecta caja');
  PERFORM pg_temp.ok((SELECT count(*) FROM auth_permisos WHERE nombre IN
      ('devoluciones.listar', 'devoluciones.ver', 'devoluciones.crear', 'devoluciones.anular')) = 4, 'T1 permisos');

  -- T2: saldos devolvibles y cruce con NC ---------------------------------
  v_comp := pg_temp.comprobante('03', v_cliente, v_almacen, v_sucursal, v_producto, 2, 40);
  SELECT id INTO v_det FROM ven_comprobante_detalle WHERE id_comprobante = v_comp;
  v_r := ven_obtener_comprobante_para_devolucion(v_comp);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T2 origen válido');
  PERFORM pg_temp.ok((v_r->'registro'->'lineas'->0->>'cantidadMax')::numeric = 2, 'T2 máximo inicial 2');
  PERFORM pg_temp.ok((v_r->'registro'->'comprobante'->>'montoDevolvibleMax')::numeric = 80, 'T2 monto máximo 80');

  INSERT INTO ven_devolucion (codigo, id_comprobante, id_cliente, id_sucursal, id_almacen, fecha, monto, estado)
  VALUES ('DEV-T2', v_comp, v_cliente, v_sucursal, v_almacen, CURRENT_DATE, 0, 1) RETURNING id INTO v_dev;
  INSERT INTO ven_devolucion_detalle (id_devolucion, id_comprobante_detalle, id_producto, cantidad, precio_unitario, importe, estado)
  VALUES (v_dev, v_det, v_producto, 1, 40, 40, 1);
  v_r := ven_obtener_comprobante_para_devolucion(v_comp);
  PERFORM pg_temp.ok((v_r->'registro'->'lineas'->0->>'cantidadMax')::numeric = 1, 'T2 máximo baja a 1 tras devolución');
  PERFORM pg_temp.ok(ven_cantidad_devuelta_linea(v_det) = 1, 'T2 devuelta por línea');
  PERFORM pg_temp.ok((SELECT (d->>'cantidad_devuelta_previa')::numeric FROM json_array_elements(
      (ven_obtener_comprobante(v_comp)->'detalles')) d LIMIT 1) = 1, 'T2 ven_obtener_comprobante expone devuelta');
  UPDATE ven_devolucion SET estado = 0 WHERE id = v_dev;
  v_r := ven_obtener_comprobante_para_devolucion(v_comp);
  PERFORM pg_temp.ok((v_r->'registro'->'lineas'->0->>'cantidadMax')::numeric = 2, 'T2 anulada no cuenta');
  DELETE FROM ven_devolucion_detalle WHERE id_devolucion = v_dev; DELETE FROM ven_devolucion WHERE id = v_dev;

  -- Basta con que la venta esté vigente: una boleta aún no aceptada por SUNAT también se puede devolver.
  UPDATE ven_comprobante SET id_estado_sunat = pg_temp.opcion('EstadoSunat', 'PENDIENTE') WHERE id = v_comp;
  PERFORM pg_temp.ok(ven_obtener_comprobante_para_devolucion(v_comp)->>'error' IS NULL, 'T2 boleta pendiente en SUNAT es origen');
  UPDATE ven_comprobante SET id_estado_sunat = NULL WHERE id = v_comp;
  PERFORM pg_temp.ok(ven_obtener_comprobante_para_devolucion(v_comp)->>'error' IS NULL, 'T2 boleta sin envío a SUNAT es origen');
  UPDATE ven_comprobante SET id_estado_sunat = pg_temp.opcion('EstadoSunat', 'BAJA') WHERE id = v_comp;
  PERFORM pg_temp.ok(ven_obtener_comprobante_para_devolucion(v_comp)->>'error' LIKE '%vigentes%', 'T2 dada de baja no es origen');
  UPDATE ven_comprobante SET id_estado_sunat = pg_temp.opcion('EstadoSunat', 'RECHAZADO') WHERE id = v_comp;
  PERFORM pg_temp.ok(ven_obtener_comprobante_para_devolucion(v_comp)->>'error' IS NOT NULL, 'T2 rechazado no es origen');
  UPDATE ven_comprobante SET id_estado_sunat = pg_temp.opcion('EstadoSunat', 'ACEPTADO') WHERE id = v_comp;

  -- T3: crear --------------------------------------------------------------
  v_stock_antes := pg_temp.stock(v_almacen, v_producto);
  v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp, 'fecha', CURRENT_DATE,
    'idAlmacen', v_almacen, 'idMotivo', v_motivo, 'monto', 40, 'idMedioPago', v_yape, 'idCuentaBancaria', v_cuenta_yape,
    'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det, 'cantidad', 1)))::jsonb, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T3a crea devolución: ' || COALESCE(v_r->>'error', ''));
  v_dev := (v_r->'registro'->>'id')::integer;
  PERFORM pg_temp.ok(pg_temp.stock(v_almacen, v_producto) = v_stock_antes + 1, 'T3a stock +1');
  PERFORM pg_temp.ok(EXISTS (SELECT 1 FROM inv_movimiento m WHERE m.estado = 1 AND m.id_documento_origen = v_dev
      AND m.id_tipo_documento_origen = pg_temp.opcion('TipoDocumentoRef', 'DEVOLUCION_VENTA')), 'T3a movimiento doc DEVOLUCION_VENTA');
  PERFORM pg_temp.ok((v_r->'registro'->>'codigo') LIKE 'DEV-%', 'T3a código DEV-');

  -- T7: una venta con devolución vigente no se edita, elimina ni convierte hasta anularla.
  UPDATE ven_comprobante SET id_estado_sunat = pg_temp.opcion('EstadoSunat', 'PENDIENTE') WHERE id = v_comp;
  v_r := ven_eliminar_comprobante(v_comp, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' LIKE '%devoluciones vigentes%DEV-%', 'T7 no se elimina con devolución vigente: ' || COALESCE(v_r->>'error', 'sin error'));
  v_r := ven_actualizar_comprobante(p_id => v_comp, p_observaciones => 'cambio', p_id_usuario_auditoria => v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' LIKE '%devoluciones vigentes%DEV-%', 'T7 no se edita con devolución vigente: ' || COALESCE(v_r->>'error', 'sin error'));
  UPDATE ven_comprobante SET id_estado_sunat = pg_temp.opcion('EstadoSunat', 'ACEPTADO') WHERE id = v_comp;

  v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp, 'fecha', CURRENT_DATE, 'idAlmacen', v_almacen,
    'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det, 'cantidad', 2)))::jsonb, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' LIKE '%no puede superar%', 'T3b saldo + 1 rechazado');
  v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp, 'fecha', CURRENT_DATE, 'idAlmacen', v_almacen,
    'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det, 'cantidad', 1)))::jsonb, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T3b saldo exacto pasa');
  v_dev2 := (v_r->'registro'->>'id')::integer;

  v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp, 'fecha', CURRENT_DATE, 'idAlmacen', v_almacen,
    'lineas', '[]'::json, 'monto', 0)::jsonb, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' LIKE '%al menos un ítem o un monto%', 'T3g vacía rechazada');

  -- (c) venta de 400 (4 x 100) con crédito de 200: 100 abonados, saldo 100.
  --     La devolución descuenta de la deuda solo el valor de lo que regresa; el dinero
  --     para el cliente nunca supera lo que pagó (400 - 100 de saldo = 300).
  v_comp_cred := pg_temp.comprobante('03', v_cliente, v_almacen, v_sucursal, v_producto, 4, 100);
  SELECT id INTO v_det_cred FROM ven_comprobante_detalle WHERE id_comprobante = v_comp_cred;
  INSERT INTO fin_cuenta (id_tipo_cuenta, id_tercero, id_comprobante_venta, fecha_emision, monto_pendiente, monto_abonado, monto_saldo, estado)
  VALUES (pg_temp.opcion('TipoCuentaFinanciera', 'COBRAR'), v_cliente, v_comp_cred, CURRENT_DATE, 200, 100, 100, 1)
  RETURNING id INTO v_cuenta;
  v_r := ven_obtener_comprobante_para_devolucion(v_comp_cred);
  PERFORM pg_temp.ok((v_r->'registro'->'credito'->>'esCredito')::boolean, 'T3c informa venta a crédito');
  PERFORM pg_temp.ok((v_r->'registro'->'credito'->>'montoCredito')::numeric = 200
      AND (v_r->'registro'->'credito'->>'montoAbonado')::numeric = 100
      AND (v_r->'registro'->'credito'->>'saldoPendiente')::numeric = 100, 'T3c informa crédito 200, abonado 100, saldo 100');
  PERFORM pg_temp.ok(NOT (ven_obtener_comprobante_para_devolucion(v_comp)->'registro'->'credito'->>'esCredito')::boolean, 'T3c contado no es crédito');
  PERFORM pg_temp.ok(ven_crear_devolucion(json_build_object('idComprobante', v_comp_cred, 'fecha', CURRENT_DATE,
    'monto', 301, 'idMedioPago', v_yape, 'idCuentaBancaria', v_cuenta_yape, 'lineas', '[]'::json)::jsonb, v_usuario)->>'error'
    LIKE '%no puede superar S/ 300.00%aún debe%', 'T3c el dinero no supera lo que el cliente pagó');

  -- parcial: regresa 0.5 (S/ 50) → descuenta 50, quedan 50 por cobrar; además se entregan 150 por Yape
  v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_cred, 'fecha', CURRENT_DATE, 'idAlmacen', v_almacen,
    'monto', 150, 'idMedioPago', v_yape, 'idCuentaBancaria', v_cuenta_yape,
    'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_cred, 'cantidad', 0.5)))::jsonb, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T3c parcial a crédito: ' || COALESCE(v_r->>'error', ''));
  v_dev_cred := (v_r->'registro'->>'id')::integer;
  PERFORM pg_temp.ok((v_r->'registro'->>'montoAplicadoDeuda')::numeric = 50, 'T3c descuenta solo lo que regresa (50)');
  PERFORM pg_temp.ok((v_r->'registro'->>'montoReembolso')::numeric = 150, 'T3c dinero entregado 150');
  PERFORM pg_temp.ok((v_r->'registro'->>'monto')::numeric = 200, 'T3c valor = deuda 50 + dinero 150');
  PERFORM pg_temp.ok((SELECT monto_saldo FROM fin_cuenta WHERE id = v_cuenta) = 50, 'T3c quedan 50 por cobrar');
  PERFORM pg_temp.ok(EXISTS (SELECT 1 FROM fin_pago p WHERE p.id_cuenta = v_cuenta AND p.estado = 1 AND p.monto = 50
      AND p.id_medio_pago = pg_temp.opcion('MedioPago', 'AJUSTE_DEVOLUCION')
      AND p.referencia = (v_r->'registro'->>'codigo') AND p.observacion LIKE '%devolución%'), 'T3c abono de ajuste con el motivo');
  PERFORM pg_temp.ok((SELECT g.monto = 150 AND g.id_medio_pago = v_yape AND g.id_cuenta_bancaria = v_cuenta_yape AND g.estado = 1
      FROM fin_caja_gasto g JOIN ven_devolucion d ON d.id_caja_gasto = g.id WHERE d.id = v_dev_cred), 'T3c Yape crea gasto 150 con su medio y cuenta');

  -- lo que regresa supera el saldo: regresa 1 (S/ 100) con 50 por cobrar → descuenta 50 y la cuenta queda en 0
  v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_cred, 'fecha', CURRENT_DATE, 'idAlmacen', v_almacen,
    'monto', 0, 'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_cred, 'cantidad', 1)))::jsonb, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T3c excedente: ' || COALESCE(v_r->>'error', ''));
  v_dev_exc := (v_r->'registro'->>'id')::integer;
  PERFORM pg_temp.ok((v_r->'registro'->>'montoAplicadoDeuda')::numeric = 50
      AND (SELECT monto_saldo FROM fin_cuenta WHERE id = v_cuenta) = 0, 'T3c descuenta hasta el saldo (50) y la cuenta queda en 0');
  v_r := ven_anular_devolucion(v_dev_exc, 'Prueba', v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL AND (SELECT monto_saldo FROM fin_cuenta WHERE id = v_cuenta) = 50,
      'T3c anular devuelve los 50 a la cuenta: ' || COALESCE(v_r->>'error', ''));

  -- solo dinero: no toca la deuda y pide medio
  PERFORM pg_temp.ok(ven_crear_devolucion(json_build_object('idComprobante', v_comp_cred, 'fecha', CURRENT_DATE,
    'monto', 5, 'lineas', '[]'::json)::jsonb, v_usuario)->>'error' LIKE '%medio de pago%', 'T3c con deuda igual pide medio');

  -- (f) Yape con la caja de la fecha CERRADA: se registra igual y el gasto queda en esa sesión
  INSERT INTO fin_caja_sesion (fecha, id_sucursal, id_estado, estado)
  VALUES (CURRENT_DATE + 52, (SELECT id_sucursal FROM ven_comprobante WHERE id = v_comp_cred), pg_temp.opcion('EstadoCaja', 'CERRADA'), 1)
  RETURNING id INTO v_sesion_c;
  v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_cred, 'fecha', CURRENT_DATE + 52,
    'monto', 5, 'idMedioPago', v_yape, 'idCuentaBancaria', v_cuenta_yape, 'lineas', '[]'::json)::jsonb, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T3f Yape con caja cerrada: ' || COALESCE(v_r->>'error', ''));
  v_dev_yc := (v_r->'registro'->>'id')::integer;
  PERFORM pg_temp.ok((SELECT g.id_sesion FROM fin_caja_gasto g JOIN ven_devolucion d ON d.id_caja_gasto = g.id
      WHERE d.id = v_dev_yc) = v_sesion_c, 'T3f gasto Yape en la sesión cerrada de su fecha');

  -- (d) efectivo sin caja abierta / con caja abierta
  IF NOT EXISTS (SELECT 1 FROM fin_caja_sesion s WHERE s.estado = 1 AND s.fecha = CURRENT_DATE + 50) THEN
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_cred, 'fecha', CURRENT_DATE + 50,
      'idAlmacen', v_almacen, 'monto', 10, 'idMedioPago', v_efectivo, 'lineas', '[]'::json)::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' LIKE '%caja abierta%', 'T3d efectivo sin caja rechazado');
  END IF;
  INSERT INTO fin_caja_sesion (fecha, id_sucursal, id_estado, estado)
  VALUES (CURRENT_DATE + 51, (SELECT id_sucursal FROM ven_comprobante WHERE id = v_comp_cred), pg_temp.opcion('EstadoCaja', 'ABIERTA'), 1)
  RETURNING id INTO v_sesion;
  v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_cred, 'fecha', CURRENT_DATE + 51,
    'idAlmacen', v_almacen, 'monto', 10, 'idMedioPago', v_efectivo, 'lineas', '[]'::json)::jsonb, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T3d efectivo con caja abierta: ' || COALESCE(v_r->>'error', ''));
  v_dev_ef := (v_r->'registro'->>'id')::integer;
  PERFORM pg_temp.ok((SELECT g.monto FROM fin_caja_gasto g JOIN ven_devolucion d ON d.id_caja_gasto = g.id
      WHERE d.id = v_dev_ef AND g.id_sesion = v_sesion) = 10, 'T3d gasto de caja 10 en la sesión');

  -- (e) balón en préstamo con 3.5 de gas
  SELECT pd.id, pd.id_prestamo, pd.id_balon, b.codigo_balon INTO v_pd, v_prestamo, v_balon, v_codigo_balon
  FROM bal_prestamo_detalle pd JOIN bal_prestamo p ON p.id = pd.id_prestamo AND p.estado = 1
  JOIN bal_balon b ON b.id = pd.id_balon AND b.estado = 1
  JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon AND eb.nombre = 'PRESTADO_CLIENTE'
  WHERE pd.estado = 1 AND pd.fecha_devolucion IS NULL ORDER BY pd.id LIMIT 1;
  IF v_pd IS NOT NULL THEN
    SELECT COALESCE(b.id_producto_gas, tb.id_gas) INTO v_gas FROM bal_balon b LEFT JOIN bal_tipo_balon tb ON tb.id = b.id_tipo_balon WHERE b.id = v_balon;
    v_comp_bal := pg_temp.comprobante('03', (SELECT id_cliente FROM bal_prestamo WHERE id = v_prestamo), v_almacen, v_sucursal, v_gas, 10, 5, v_balon);
    UPDATE bal_prestamo SET id_comprobante_venta = v_comp_bal WHERE id = v_prestamo;
    SELECT id INTO v_det_bal FROM ven_comprobante_detalle WHERE id_comprobante = v_comp_bal;
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_bal, 'fecha', CURRENT_DATE, 'idAlmacen', v_almacen,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_bal, 'devolverBalon', false, 'cantidad', 3.5)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' LIKE '%al menos un balón%', 'T3h gas sin balón rechazado: ' || COALESCE(v_r->>'error', 'sin error'));
    v_r := ven_obtener_comprobante_para_devolucion(v_comp_bal);
    PERFORM pg_temp.ok(v_r->'registro'->'lineas'->0->>'situacionBalon' = 'PRESTAMO', 'T3e situación PRESTAMO');
    v_gas_antes := pg_temp.stock(v_almacen, v_gas);
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_bal, 'fecha', CURRENT_DATE, 'idAlmacen', v_almacen,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_bal, 'devolverBalon', true, 'cantidad', 3.5)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T3e balón con gas: ' || COALESCE(v_r->>'error', ''));
    v_dev_bal := (v_r->'registro'->>'id')::integer;
    PERFORM pg_temp.ok((SELECT eb.nombre = 'DISPONIBLE' AND b.id_almacen = v_almacen FROM bal_balon b
        JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon WHERE b.id = v_balon), 'T3e balón DISPONIBLE en almacén');
    PERFORM pg_temp.ok((SELECT fecha_devolucion IS NOT NULL FROM bal_prestamo_detalle WHERE id = v_pd), 'T3e préstamo cerrado');
    PERFORM pg_temp.ok(pg_temp.stock(v_almacen, v_gas) = v_gas_antes + 3.5, 'T3e gas +3.5');
  END IF;

  -- (f) envase vendido con baja aprobada
  SELECT bb.id, bb.id_balon INTO v_baja, v_balon FROM bal_baja_balon bb
  JOIN gen_lista_opciones mb ON mb.id = bb.id_motivo_baja AND mb.nombre = 'VENDIDO'
  WHERE bb.estado = 1 AND bb.estado_aprobacion = 'APROBADA' ORDER BY bb.id LIMIT 1;
  IF v_baja IS NOT NULL THEN
    v_comp_vend := pg_temp.comprobante('03', v_cliente, v_almacen, v_sucursal, v_producto, 1, 300, v_balon);
    UPDATE bal_baja_balon SET id_comprobante_venta = v_comp_vend WHERE id = v_baja;
    SELECT id INTO v_det_vend FROM ven_comprobante_detalle WHERE id_comprobante = v_comp_vend;
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_vend, 'fecha', CURRENT_DATE, 'idAlmacen', v_almacen,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_vend, 'devolverBalon', true, 'cantidad', 0)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T3f envase vendido: ' || COALESCE(v_r->>'error', ''));
    v_dev_vend := (v_r->'registro'->>'id')::integer;
    PERFORM pg_temp.ok((SELECT eb.nombre = 'DISPONIBLE' FROM bal_balon b JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
        WHERE b.id = v_balon), 'T3f balón reactivado DISPONIBLE');
    PERFORM pg_temp.ok(EXISTS (SELECT 1 FROM bal_balon_estado_historial h WHERE h.id_balon = v_balon
        AND h.tipo_evento = 'REACTIVACION' AND h.observacion LIKE '%DEV-%'), 'T3f historial REACTIVACION');
  END IF;

  -- T4: anular -------------------------------------------------------------
  v_stock_antes := pg_temp.stock(v_almacen, v_producto);
  v_r := ven_anular_devolucion(v_dev, 'Prueba', v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T4a anula: ' || COALESCE(v_r->>'error', ''));
  PERFORM pg_temp.ok(pg_temp.stock(v_almacen, v_producto) = v_stock_antes - 1, 'T4a stock vuelve');
  PERFORM pg_temp.ok(ven_anular_devolucion(v_dev, 'Otra vez', v_usuario)->>'error' LIKE '%anulada%', 'T4 doble anulación rechazada');

  v_r := ven_anular_devolucion(v_dev_cred, 'Prueba', v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T4c anula crédito: ' || COALESCE(v_r->>'error', ''));
  PERFORM pg_temp.ok((SELECT monto_saldo FROM fin_cuenta WHERE id = v_cuenta) = 100, 'T4c la deuda vuelve a 100');
  PERFORM pg_temp.ok((SELECT g.estado FROM fin_caja_gasto g JOIN ven_devolucion d ON d.id_caja_gasto = g.id WHERE d.id = v_dev_cred) = 0, 'T4c gasto Yape anulado');
  v_r := ven_anular_devolucion(v_dev_yc, 'Prueba', v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T4f anula Yape con caja cerrada: ' || COALESCE(v_r->>'error', ''));
  PERFORM pg_temp.ok((SELECT g.estado FROM fin_caja_gasto g JOIN ven_devolucion d ON d.id_caja_gasto = g.id WHERE d.id = v_dev_yc) = 0, 'T4f gasto Yape anulado');

  UPDATE fin_caja_sesion SET id_estado = pg_temp.opcion('EstadoCaja', 'CERRADA') WHERE id = v_sesion;
  v_r := ven_anular_devolucion(v_dev_ef, 'Prueba', v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' LIKE '%caja%', 'T4d efectivo con caja cerrada rechazado');
  UPDATE fin_caja_sesion SET id_estado = pg_temp.opcion('EstadoCaja', 'ABIERTA') WHERE id = v_sesion;
  v_r := ven_anular_devolucion(v_dev_ef, 'Prueba', v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T4d efectivo con caja abierta: ' || COALESCE(v_r->>'error', ''));
  PERFORM pg_temp.ok((SELECT g.estado FROM fin_caja_gasto g JOIN ven_devolucion d ON d.id_caja_gasto = g.id WHERE d.id = v_dev_ef) = 0, 'T4d gasto anulado');

  IF v_dev_bal IS NOT NULL THEN
    v_gas_antes := pg_temp.stock(v_almacen, v_gas);
    v_r := ven_anular_devolucion(v_dev_bal, 'Prueba', v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T4e anula balón: ' || COALESCE(v_r->>'error', ''));
    PERFORM pg_temp.ok((SELECT eb.nombre = 'PRESTADO_CLIENTE' FROM bal_balon b JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon
        JOIN bal_prestamo_detalle pd ON pd.id_balon = b.id WHERE pd.id = v_pd), 'T4e balón vuelve al cliente');
    PERFORM pg_temp.ok((SELECT fecha_devolucion IS NULL FROM bal_prestamo_detalle WHERE id = v_pd), 'T4e préstamo reabierto');
    PERFORM pg_temp.ok(pg_temp.stock(v_almacen, v_gas) = v_gas_antes - 3.5, 'T4e gas −3.5');

    -- T6: garantía del balón prestado: se devuelve en la misma devolución y se revierte al anular
    UPDATE ven_garantia SET estado = 0 WHERE id_prestamo_detalle = v_pd;
    INSERT INTO ven_garantia (id_cliente, id_prestamo, id_prestamo_detalle, fecha_registro, monto_cobrado, monto_saldo, id_estado, estado)
    VALUES ((SELECT id_cliente FROM bal_prestamo WHERE id = v_prestamo), v_prestamo, v_pd, CURRENT_DATE, 100, 100,
            pg_temp.opcion('EstadoGarantia', 'ACTIVA'), 1)
    RETURNING id INTO v_garantia;
    INSERT INTO ven_garantia_movimiento (id_garantia, id_tipo_movimiento, id_comprobante, fecha, monto, id_sucursal, id_medio_pago, estado)
    VALUES (v_garantia, pg_temp.opcion('TipoMovimientoGarantia', 'COBRO'), v_comp_bal, CURRENT_DATE, 100,
            (SELECT id_sucursal FROM ven_comprobante WHERE id = v_comp_bal), v_efectivo, 1);
    v_r := ven_obtener_comprobante_para_devolucion(v_comp_bal);
    PERFORM pg_temp.ok((v_r->'registro'->'lineas'->0->'garantia'->>'id')::integer = v_garantia
      AND (v_r->'registro'->'lineas'->0->'garantia'->>'saldo')::numeric = 100, 'T6 informa la garantía del balón (saldo 100)');
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_bal, 'fecha', CURRENT_DATE + 53, 'idAlmacen', v_almacen,
      'idMedioPago', v_yape, 'idCuentaBancaria', v_cuenta_yape,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_bal, 'devolverBalon', true, 'cantidad', 0, 'montoGarantia', 120)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' LIKE '%garantía%no puede superar S/ 100.00%', 'T6 garantía mayor al saldo rechazada: ' || COALESCE(v_r->>'error', 'sin error'));
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_bal, 'fecha', CURRENT_DATE + 53, 'idAlmacen', v_almacen,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_bal, 'devolverBalon', true, 'cantidad', 0, 'montoGarantia', 60)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' LIKE '%medio de pago%', 'T6 garantía sin medio rechazada: ' || COALESCE(v_r->>'error', 'sin error'));
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_bal, 'fecha', CURRENT_DATE + 53, 'idAlmacen', v_almacen,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_bal, 'devolverBalon', false, 'cantidad', 0, 'montoGarantia', 60)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' LIKE '%garantía%balón%', 'T6 garantía sin devolver el balón rechazada: ' || COALESCE(v_r->>'error', 'sin error'));
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_bal, 'fecha', CURRENT_DATE + 53, 'idAlmacen', v_almacen,
      'idMedioPago', v_yape, 'idCuentaBancaria', v_cuenta_yape,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_bal, 'devolverBalon', true, 'cantidad', 0, 'montoGarantia', 60)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' LIKE '%garantía%caja abierta%', 'T6 garantía sin caja abierta rechazada: ' || COALESCE(v_r->>'error', 'sin error'));
    INSERT INTO fin_caja_sesion (fecha, id_sucursal, id_estado, estado)
    VALUES (CURRENT_DATE + 53, (SELECT id_sucursal FROM ven_comprobante WHERE id = v_comp_bal), pg_temp.opcion('EstadoCaja', 'ABIERTA'), 1);
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_bal, 'fecha', CURRENT_DATE + 53, 'idAlmacen', v_almacen,
      'idMedioPago', v_yape, 'idCuentaBancaria', v_cuenta_yape,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle', v_det_bal, 'devolverBalon', true, 'cantidad', 0, 'montoGarantia', 60)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T6 devuelve balón y garantía: ' || COALESCE(v_r->>'error', ''));
    v_dev_gar := (v_r->'registro'->>'id')::integer;
    PERFORM pg_temp.ok((v_r->'registro'->>'montoGarantia')::numeric = 60, 'T6 la devolución registra S/ 60 de garantía');
    PERFORM pg_temp.ok((v_r->'registro'->>'montoReembolso')::numeric = 0 AND v_r->'registro'->>'idCajaGasto' IS NULL,
      'T6 la garantía no es gasto ni dinero de la venta');
    PERFORM pg_temp.ok((SELECT g.monto_saldo = 40 AND g.monto_devuelto = 60 AND eg.nombre = 'PARCIAL'
        FROM ven_garantia g JOIN gen_lista_opciones eg ON eg.id = g.id_estado WHERE g.id = v_garantia), 'T6 garantía queda PARCIAL con saldo 40');
    PERFORM pg_temp.ok(EXISTS (SELECT 1 FROM ven_garantia_movimiento gm WHERE gm.id_garantia = v_garantia AND gm.estado = 1
        AND gm.id_tipo_movimiento = pg_temp.opcion('TipoMovimientoGarantia', 'DEVOLUCION') AND gm.monto = 60
        AND gm.id_medio_pago = v_yape AND gm.id_comprobante = v_comp_bal AND gm.observacion LIKE '%DEV-%'),
      'T6 movimiento DEVOLUCION 60 por Yape con el código');
    PERFORM pg_temp.ok((SELECT fecha_devolucion IS NOT NULL FROM bal_prestamo_detalle WHERE id = v_pd), 'T6 préstamo cerrado');
    v_r := ven_anular_devolucion(v_dev_gar, 'Prueba', v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T6 anula con garantía: ' || COALESCE(v_r->>'error', ''));
    PERFORM pg_temp.ok((SELECT g.monto_saldo = 100 AND g.monto_devuelto = 0 AND eg.nombre = 'ACTIVA' AND g.fecha_reembolso IS NULL
        FROM ven_garantia g JOIN gen_lista_opciones eg ON eg.id = g.id_estado WHERE g.id = v_garantia), 'T6 al anular la garantía vuelve a ACTIVA con 100');
    PERFORM pg_temp.ok(NOT EXISTS (SELECT 1 FROM ven_garantia_movimiento gm WHERE gm.id_garantia = v_garantia AND gm.estado = 1
        AND gm.id_tipo_movimiento = pg_temp.opcion('TipoMovimientoGarantia', 'DEVOLUCION')), 'T6 movimiento de devolución anulado');
    PERFORM pg_temp.ok((SELECT fecha_devolucion IS NULL FROM bal_prestamo_detalle WHERE id = v_pd), 'T6 préstamo reabierto');

    -- T9: renovación de préstamo: el préstamo se enlaza a la venta, no a la línea (sin balón).
    -- La devolución igual reconoce el balón y su garantía, y lo cierra y revierte como cualquier préstamo.
    v_comp_ren := pg_temp.comprobante('03', (SELECT id_cliente FROM bal_prestamo WHERE id = v_prestamo), v_almacen, v_sucursal, v_gas, 10, 5);
    UPDATE bal_prestamo SET id_comprobante_venta = v_comp_ren WHERE id = v_prestamo;
    v_r := ven_obtener_comprobante_para_devolucion(v_comp_ren);
    PERFORM pg_temp.ok((v_r->'registro'->'lineas'->0->>'idBalon')::integer = (SELECT id_balon FROM bal_prestamo_detalle WHERE id = v_pd)
      AND v_r->'registro'->'lineas'->0->>'situacionBalon' = 'PRESTAMO', 'T9 la línea de la renovación toma el balón del préstamo: '
      || COALESCE(v_r->'registro'->'lineas'->0->>'situacionBalon', 'null'));
    PERFORM pg_temp.ok((v_r->'registro'->'lineas'->0->'garantia'->>'saldo')::numeric = 100, 'T9 informa la garantía de la renovación (100)');
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_ren, 'fecha', CURRENT_DATE + 53, 'idAlmacen', v_almacen,
      'idMedioPago', v_yape, 'idCuentaBancaria', v_cuenta_yape,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle', (SELECT id FROM ven_comprobante_detalle WHERE id_comprobante = v_comp_ren),
        'devolverBalon', true, 'cantidad', 0, 'montoGarantia', 100)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T9 devuelve balón y garantía de la renovación: ' || COALESCE(v_r->>'error', ''));
    PERFORM pg_temp.ok((SELECT fecha_devolucion IS NOT NULL FROM bal_prestamo_detalle WHERE id = v_pd)
      AND (SELECT eg.nombre = 'DEVUELTA' FROM ven_garantia g JOIN gen_lista_opciones eg ON eg.id = g.id_estado WHERE g.id = v_garantia),
      'T9 préstamo cerrado y garantía DEVUELTA');
    v_r := ven_anular_devolucion((v_r->'registro'->>'id')::integer, 'Prueba', v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' IS NULL AND (SELECT fecha_devolucion IS NULL FROM bal_prestamo_detalle WHERE id = v_pd)
      AND (SELECT monto_saldo FROM ven_garantia WHERE id = v_garantia) = 100, 'T9 anular reabre préstamo y garantía: ' || COALESCE(v_r->>'error', ''));
    UPDATE bal_prestamo SET id_comprobante_venta = v_comp_bal WHERE id = v_prestamo;

    -- T8: venta solo de gas (el cliente trajo su cilindro, no hay balón en la línea):
    -- no se exige marcar balón y el gas vuelve como cualquier producto.
    v_comp_gas := pg_temp.comprobante('03', v_cliente, v_almacen, v_sucursal, v_gas, 70, 2);
    v_r := ven_obtener_comprobante_para_devolucion(v_comp_gas);
    PERFORM pg_temp.ok(v_r->'registro'->'lineas'->0->>'idBalon' IS NULL
      AND (v_r->'registro'->'lineas'->0->>'cantidadMax')::numeric = 70, 'T8 gas sin balón: devolvible 70');
    v_gas_antes := pg_temp.stock(v_almacen, v_gas);
    v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp_gas, 'fecha', CURRENT_DATE, 'idAlmacen', v_almacen,
      'lineas', json_build_array(json_build_object('idComprobanteDetalle',
        (SELECT id FROM ven_comprobante_detalle WHERE id_comprobante = v_comp_gas), 'cantidad', 35)))::jsonb, v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T8 devuelve gas sin marcar balón: ' || COALESCE(v_r->>'error', ''));
    PERFORM pg_temp.ok(pg_temp.stock(v_almacen, v_gas) = v_gas_antes + 35, 'T8 gas +35');

    -- T5: el balón ya cerró el ciclo de esta venta => "RETORNADO", sin gas devolvible
    v_r := ven_obtener_comprobante_para_devolucion(v_comp_bal);
    PERFORM pg_temp.ok(v_r->'registro'->'lineas'->0->>'situacionBalon' = 'PRESTAMO', 'T5 préstamo abierto sigue en PRESTAMO');
    UPDATE bal_prestamo_detalle SET fecha_devolucion = NOW() WHERE id = v_pd;
    v_r := ven_obtener_comprobante_para_devolucion(v_comp_bal);
    PERFORM pg_temp.ok(v_r->'registro'->'lineas'->0->>'situacionBalon' = 'RETORNADO', 'T5a préstamo cerrado => RETORNADO: '
      || COALESCE(v_r->'registro'->'lineas'->0->>'situacionBalon', 'null'));
    PERFORM pg_temp.ok((v_r->'registro'->'lineas'->0->>'cantidadMax')::numeric = 0, 'T5a sin gas devolvible');
    UPDATE bal_prestamo_detalle SET fecha_devolucion = NULL WHERE id = v_pd;
    -- (v_balon se reasignó en la sección del envase vendido: se usa el balón del préstamo)
    v_comp_post := pg_temp.comprobante('03', v_cliente, v_almacen, v_sucursal, v_gas, 10, 5,
      (SELECT id_balon FROM bal_prestamo_detalle WHERE id = v_pd));
    v_r := ven_obtener_comprobante_para_devolucion(v_comp_bal);
    PERFORM pg_temp.ok(v_r->'registro'->'lineas'->0->>'situacionBalon' = 'RETORNADO', 'T5b balón en una venta posterior => RETORNADO: ' || COALESCE(v_r->'registro'->'lineas'->0->>'situacionBalon', 'null') || ' ' || COALESCE(v_r->>'error',''));
    PERFORM pg_temp.ok(NOT (v_r->'registro'->'lineas'->0->>'puedeDevolverBalon')::boolean, 'T5b no se puede marcar el balón');
  END IF;

  IF v_dev_vend IS NOT NULL THEN
    -- Balón usado después: un movimiento posterior bloquea la anulación.
    PERFORM inv_registrar_movimiento(p_naturaleza => 'BALON', p_codigo_tipo_movimiento => 'SALIDA_PRESTAMO',
      p_id_balon => v_balon, p_cantidad => 1, p_id_almacen_origen => v_almacen, p_id_cliente => v_cliente,
      p_glosa => 'Uso posterior (prueba)', p_id_usuario_auditoria => v_usuario, p_forzar => TRUE);
    v_r := ven_anular_devolucion(v_dev_vend, 'Prueba', v_usuario);
    PERFORM pg_temp.ok(v_r->>'error' LIKE '%ya se usó en otra operación%', 'T4f balón usado después bloquea');
  END IF;

  -- T5: listado, detalle y dashboard ---------------------------------------
  v_r := ven_listar_devoluciones(NULL, 50, 0, v_cliente, CURRENT_DATE, CURRENT_DATE, false);
  PERFORM pg_temp.ok((v_r->>'total')::integer >= 1, 'T5 lista por cliente y fecha');
  PERFORM pg_temp.ok(NOT EXISTS (SELECT 1 FROM json_array_elements(v_r->'registros') r WHERE (r->>'id')::integer = v_dev),
    'T5 lista excluye anuladas');
  v_r := ven_obtener_devolucion(v_dev2);
  PERFORM pg_temp.ok(json_array_length(v_r->'registro'->'detalles') = 1, 'T5 detalle con líneas');
  PERFORM pg_temp.ok(json_array_length(v_r->'registro'->'movimientos') >= 1, 'T5 detalle con movimientos');

  -- La venta es de hoy y la devolución de +60 días: en ese rango solo cuenta la devolución.
  v_comp2 := pg_temp.comprobante('03', v_cliente, v_almacen, v_sucursal, v_producto, 1, 30);
  v_netas_antes := dash_ventas_netas(CURRENT_DATE + 60, CURRENT_DATE + 60, v_cliente);
  v_r := ven_crear_devolucion(json_build_object('idComprobante', v_comp2, 'fecha', CURRENT_DATE + 60, 'idAlmacen', v_almacen,
    'monto', 5, 'idMedioPago', v_yape, 'idCuentaBancaria', v_cuenta_yape, 'lineas', '[]'::json)::jsonb, v_usuario);
  PERFORM pg_temp.ok(v_r->>'error' IS NULL, 'T5 devolución en otro rango: ' || COALESCE(v_r->>'error', ''));
  v_netas_despues := dash_ventas_netas(CURRENT_DATE + 60, CURRENT_DATE + 60, v_cliente);
  PERFORM pg_temp.ok(v_netas_antes - v_netas_despues = 5, 'T5 ventas netas restan la devolución del rango');
  PERFORM pg_temp.ok((dash_devoluciones(CURRENT_DATE + 61, CURRENT_DATE + 61, v_cliente)->>'total')::numeric = 0, 'T5 fuera de rango no resta');
  PERFORM pg_temp.ok((dash_devoluciones(CURRENT_DATE + 60, CURRENT_DATE + 60, v_cliente)->>'total')::numeric = 5, 'T5 dash_devoluciones total');
  PERFORM pg_temp.ok((dash_devoluciones(CURRENT_DATE + 60, CURRENT_DATE + 60, v_cliente)->>'cantidad')::integer = 1, 'T5 dash_devoluciones cantidad');
  PERFORM ven_anular_devolucion((v_r->'registro'->>'id')::integer, 'Prueba', v_usuario);
  PERFORM pg_temp.ok(dash_ventas_netas(CURRENT_DATE + 60, CURRENT_DATE + 60, v_cliente) = v_netas_antes, 'T5 anulada no resta');
END $$;

SELECT label FROM dev_results ORDER BY label;
ROLLBACK;
