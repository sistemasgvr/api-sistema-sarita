-- Ejecutar SOLO en una base local que ya tenga aplicada
-- database_sql/migraciones/20261228_recarga_varias_compras.sql y 20261229_anular_compra_retira_ingreso.sql.
-- Nunca en DEV/PROD.
-- Recarga en planta externa: varias compras por guía, ingreso de cilindros por partes y stock de gas.
-- Crea sus propios datos. Todo se revierte (ROLLBACK).
BEGIN;
CREATE TEMP TABLE rvc_results(label text);
CREATE FUNCTION pg_temp.ok(condition boolean, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF condition IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL: %',label; END IF;
  INSERT INTO rvc_results VALUES(label);
END $$;
CREATE FUNCTION pg_temp.op(p_lista text, p_nombre text) RETURNS integer LANGUAGE sql AS $$
  SELECT lo.id FROM gen_lista_opciones lo JOIN gen_lista l ON l.id = lo.id_lista
  WHERE l.nombre = p_lista AND lo.nombre = p_nombre AND lo.estado = 1 LIMIT 1 $$;

-- ---------- Datos ----------
CREATE TEMP TABLE fx(usuario int, sucursal int, alm1 int, alm2 int, prov int, cliente int, oxi int, nitro int,
                     t_oxi int, t_nitro int, t_sin int, medio int);
DO $$
DECLARE f fx;
BEGIN
  INSERT INTO auth_usuarios(nombre, correo, contrasena) VALUES ('RVC', 'rvc@prueba.local', 'x') RETURNING id INTO f.usuario;
  INSERT INTO gen_sucursal(nombre, codigo) VALUES ('RVC', 'RVC') RETURNING id INTO f.sucursal;
  INSERT INTO gen_almacen(nombre, id_sucursal) VALUES ('RVC 1', f.sucursal) RETURNING id INTO f.alm1;
  INSERT INTO gen_almacen(nombre, id_sucursal) VALUES ('RVC 2', f.sucursal) RETURNING id INTO f.alm2;
  INSERT INTO cli_clientes(razon_social) VALUES ('RVC PLANTA SAC') RETURNING id INTO f.prov;
  INSERT INTO cli_clientes(razon_social) VALUES ('RVC CLIENTE SAC') RETURNING id INTO f.cliente;
  INSERT INTO pro_producto(codigo, nombre, id_unidad_medida, es_gas, afecta_stock)
    VALUES ('RVC-OXI', 'RVC OXIGENO', pg_temp.op('UnidadMedida','MT3'), true, true) RETURNING id INTO f.oxi;
  INSERT INTO pro_producto(codigo, nombre, id_unidad_medida, es_gas, afecta_stock)
    VALUES ('RVC-NIT', 'RVC NITROGENO', pg_temp.op('UnidadMedida','MT3'), true, true) RETURNING id INTO f.nitro;
  INSERT INTO bal_tipo_balon(nombre, id_gas, capacidad, id_unidad_medida)
    VALUES ('RVC OXI 10', f.oxi, 10, pg_temp.op('UnidadMedida','MT3')) RETURNING id INTO f.t_oxi;
  INSERT INTO bal_tipo_balon(nombre, id_gas, capacidad, id_unidad_medida)
    VALUES ('RVC NIT 5', f.nitro, 5, pg_temp.op('UnidadMedida','MT3')) RETURNING id INTO f.t_nitro;
  INSERT INTO bal_tipo_balon(nombre, id_gas) VALUES ('RVC SIN CAPACIDAD', f.oxi) RETURNING id INTO f.t_sin;
  SELECT min(c.id_medio_pago) INTO f.medio FROM fin_medio_pago_config c
    WHERE c.estado = 1 AND NOT c.afecta_caja AND NOT c.requiere_cuenta_bancaria AND NOT c.es_credito;
  INSERT INTO fx VALUES (f.*);
END $$;

CREATE SEQUENCE pg_temp.sq;
CREATE FUNCTION pg_temp.balones(p_n int, p_tipo int) RETURNS int[] LANGUAGE plpgsql AS $$
DECLARE v int[] := '{}'; v_id int; f fx;
BEGIN
  SELECT * INTO f FROM fx;
  FOR i IN 1..p_n LOOP
    INSERT INTO bal_balon(codigo_balon, id_tipo_balon, id_producto_gas, id_almacen, id_estado_balon)
    SELECT 'RVC-' || nextval('pg_temp.sq'), p_tipo, t.id_gas, f.alm1, pg_temp.op('EstadoBalon','DISPONIBLE')
    FROM bal_tipo_balon t WHERE t.id = p_tipo RETURNING id INTO v_id;
    v := v || v_id;
  END LOOP;
  RETURN v;
END $$;

-- Guía de recarga generada; p_gas = {"<id_producto>": cantidad} declara gas en la guía.
CREATE FUNCTION pg_temp.guia(p_balones int[], p_gas jsonb DEFAULT '{}') RETURNS int LANGUAGE plpgsql AS $$
DECLARE v int; f fx; r record; v_item int := 0; j json; b int;
BEGIN
  SELECT * INTO f FROM fx;
  INSERT INTO doc_salida(numero, id_tipo_orden, id_estado_ciclo, id_sucursal, id_almacen, id_proveedor, fecha)
  VALUES ('RVC-G' || nextval('pg_temp.sq'), pg_temp.op('TipoOrdenSalida','RECARGA_PLANTA_EXTERNA'),
          pg_temp.op('EstadoCicloSalida','BORRADOR'), f.sucursal, f.alm1, f.prov, CURRENT_DATE - 10) RETURNING id INTO v;
  FOREACH b IN ARRAY p_balones LOOP
    v_item := v_item + 1;
    INSERT INTO doc_salida_detalle(id_doc_salida, item, id_balon, cantidad) VALUES (v, v_item, b, 1);
  END LOOP;
  FOR r IN SELECT * FROM jsonb_each_text(p_gas) LOOP
    v_item := v_item + 1;
    INSERT INTO doc_salida_detalle(id_doc_salida, item, id_producto, cantidad, id_unidad_medida)
    VALUES (v, v_item, r.key::int, r.value::numeric, pg_temp.op('UnidadMedida','MT3'));
    INSERT INTO pro_stock(id_almacen, id_producto, stock) SELECT f.alm1, r.key::int, 0
    WHERE NOT EXISTS (SELECT 1 FROM pro_stock WHERE id_almacen = f.alm1 AND id_producto = r.key::int);
    UPDATE pro_stock SET stock = stock + r.value::numeric WHERE id_almacen = f.alm1 AND id_producto = r.key::int;
  END LOOP;
  j := doc_generar_salida(v, f.usuario);
  IF j->>'error' IS NOT NULL THEN RAISE EXCEPTION 'guia: %', j->>'error'; END IF;
  RETURN v;
END $$;

CREATE FUNCTION pg_temp.compra(p_guia int, p_gas jsonb, p_cubiertos int[] DEFAULT NULL, p_llegados int[] DEFAULT NULL,
                               p_retorno boolean DEFAULT false, p_numero text DEFAULT NULL,
                               p_gas_llegados jsonb DEFAULT NULL) RETURNS json LANGUAGE plpgsql AS $$
DECLARE f fx;
BEGIN
  SELECT * INTO f FROM fx;
  RETURN com_crear_compra(
    p_id_tipo_comprobante => NULL, p_serie => 'F001', p_numero => COALESCE(p_numero, nextval('pg_temp.sq')::text),
    p_fecha => CURRENT_DATE, p_id_proveedor => f.prov, p_id_almacen => f.alm1,
    p_detalles => (SELECT jsonb_agg(jsonb_build_object('id_producto', key::int, 'cantidad', value::numeric, 'precio_unitario', 2,
                                                       'id_unidad_medida', pg_temp.op('UnidadMedida','MT3')))
                   FROM jsonb_each_text(p_gas)),
    p_id_doc_salida => p_guia, p_id_sucursal => f.sucursal, p_id_usuario_auditoria => f.usuario,
    p_registrar_retorno_balones => p_retorno, p_id_medio_pago => f.medio,
    p_balones_cubiertos => p_cubiertos, p_balones_llegados => p_llegados, p_gas_llegados => p_gas_llegados);
END $$;
CREATE FUNCTION pg_temp.idc(j json) RETURNS int LANGUAGE plpgsql AS $$
BEGIN
  IF j->>'error' IS NOT NULL THEN RAISE EXCEPTION 'compra: %', j->>'error'; END IF;
  RETURN (j->'registro'->'cabecera'->>'id')::int;
END $$;
CREATE FUNCTION pg_temp.ingreso(p_guia int, p_balones int[] DEFAULT NULL, p_alm int DEFAULT NULL, p_ph date DEFAULT NULL,
                                p_lote int DEFAULT NULL, p_gas_llegados jsonb DEFAULT NULL) RETURNS json LANGUAGE plpgsql AS $$
DECLARE f fx;
BEGIN
  SELECT * INTO f FROM fx;
  RETURN bal_finalizar_recarga_planta(
    p_id_recarga_planta => p_guia, p_id_comprobante_compra => NULL, p_fecha_llegada_almacen => CURRENT_DATE - 3,
    p_id_almacen => COALESCE(p_alm, f.alm1), p_guardar_balones_almacen => true, p_fecha_prueba_hidrostatica => p_ph,
    p_id_usuario_auditoria => f.usuario, p_id_lote_protocolo => p_lote, p_balones => p_balones,
    p_serie_guia_ingreso => 'T002', p_numero_guia_ingreso => '8', p_gas_llegados => p_gas_llegados);
END $$;
CREATE FUNCTION pg_temp.stock(p_prod int, p_alm int DEFAULT NULL) RETURNS numeric LANGUAGE sql AS $$
  SELECT COALESCE(sum(s.stock), 0) FROM pro_stock s, fx
  WHERE s.id_producto = p_prod AND s.id_almacen = COALESCE(p_alm, fx.alm1) AND s.estado = 1 $$;
CREATE FUNCTION pg_temp.estado(p_balon int) RETURNS text LANGUAGE sql AS $$
  SELECT eb.nombre FROM bal_balon b JOIN gen_lista_opciones eb ON eb.id = b.id_estado_balon WHERE b.id = p_balon $$;
CREATE FUNCTION pg_temp.err(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE j json;
BEGIN
  EXECUTE p_sql INTO j;
  RETURN j->>'error';
EXCEPTION WHEN OTHERS THEN RETURN SQLERRM;
END $$;
CREATE FUNCTION pg_temp.cnt(p_guia int) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws('/', count(*), count(*) FILTER (WHERE llego), count(id_comprobante_compra))
  FROM bal_cilindros_recarga_planta(p_guia) $$;
CREATE FUNCTION pg_temp.limpia() RETURNS void LANGUAGE sql AS $$
  UPDATE pro_stock SET stock = 0 WHERE id_producto IN (SELECT oxi FROM fx UNION SELECT nitro FROM fx) $$;

-- ---------- T2: ingreso por partes y gas ----------
DO $$
DECLARE f fx; b int[]; g int; j json; x int[]; v_lote int; e text;
BEGIN
  SELECT * INTO f FROM fx;
  -- Gas declarado en la guía: 36 m3 en 4 cilindros
  b := pg_temp.balones(4, f.t_oxi);
  g := pg_temp.guia(b, jsonb_build_object(f.oxi, 36));
  PERFORM pg_temp.ok(pg_temp.estado(b[1]) = 'EN_RECARGA_EXTERNA' AND pg_temp.cnt(g) = '4/0/0', 'guia generada: 4 en planta');
  PERFORM pg_temp.limpia();
  INSERT INTO bal_lote_protocolo(numero_lote) VALUES ('RVC-L1') RETURNING id INTO v_lote;
  j := pg_temp.ingreso(g, b[1:2], NULL, CURRENT_DATE - 30, v_lote);
  PERFORM pg_temp.ok(j->>'error' IS NULL, 'ingreso parcial sin error: ' || COALESCE(j->>'error',''));
  PERFORM pg_temp.ok(pg_temp.cnt(g) = '4/2/0', 'ingreso parcial: 2 de 4');
  PERFORM pg_temp.ok(pg_temp.estado(b[1]) = 'DISPONIBLE' AND pg_temp.estado(b[3]) = 'EN_RECARGA_EXTERNA', 'solo se mueven los elegidos');
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 18, 'entra la mitad del gas declarado');
  PERFORM pg_temp.ok((SELECT count(*) FROM bal_balon_ph_historial WHERE id_doc_salida = g AND estado = 1) = 2, 'P.H. solo en los ingresados');
  PERFORM pg_temp.ok((SELECT count(*) FROM bal_balon WHERE id_lote_protocolo_vigente = v_lote) = 2, 'lote solo en los ingresados');
  PERFORM pg_temp.ok((SELECT count(*) FROM doc_salida_detalle WHERE id_doc_salida = g AND fecha_llegada = CURRENT_DATE - 3
                       AND id_almacen_llegada = f.alm1 AND serie_guia_ingreso = 'T002' AND numero_guia_ingreso = '8') = 2, 'fecha, almacen y guia del proveedor por cilindro');
  PERFORM pg_temp.ok(pg_temp.ingreso(g, b[2:3])->>'error' LIKE '%ya ingres%', 'cilindro ya ingresado se rechaza');
  PERFORM pg_temp.ok(pg_temp.estado(b[3]) = 'EN_RECARGA_EXTERNA' AND pg_temp.stock(f.oxi) = 18, 'el rechazo no mueve a los demas');
  x := pg_temp.balones(1, f.t_oxi);
  PERFORM pg_temp.ok(pg_temp.ingreso(g, x)->>'error' LIKE '%no pertenece%', 'cilindro ajeno se rechaza');
  PERFORM pg_temp.ok(pg_temp.ingreso(g, '{}'::int[])->>'error' IS NOT NULL, 'lista vacia se rechaza');
  -- b[4] fue movido a mano a un cliente
  UPDATE bal_balon SET id_estado_balon = pg_temp.op('EstadoBalon','EN_PODER_CLIENTE') WHERE id = b[4];
  e := pg_temp.ingreso(g, b[3:4])->>'error';
  PERFORM pg_temp.ok(e LIKE '%' || (SELECT codigo_balon FROM bal_balon WHERE id = b[4]) || '%' AND pg_temp.cnt(g) = '4/2/0', 'cilindro con cliente: rechaza con su codigo');
  UPDATE bal_balon SET id_estado_balon = pg_temp.op('EstadoBalon','EN_RECARGA_EXTERNA') WHERE id = b[4];
  -- repetido cuenta una vez, en otro almacen
  j := pg_temp.ingreso(g, ARRAY[b[3], b[3]], f.alm2);
  PERFORM pg_temp.ok(j->>'error' IS NULL AND pg_temp.stock(f.oxi) = 18 AND pg_temp.stock(f.oxi, f.alm2) = 9, 'el gas entra al almacen donde llego el cilindro');
  j := pg_temp.ingreso(g);
  PERFORM pg_temp.ok(j->>'error' IS NULL AND pg_temp.cnt(g) = '4/4/0' AND pg_temp.stock(f.oxi) + pg_temp.stock(f.oxi, f.alm2) = 36, 'sin lista ingresa el resto y el total cuadra');
  PERFORM pg_temp.ok(pg_temp.ingreso(g)->>'error' LIKE '%ya fue registrado%', 'guia completa: no se repite');

  -- Gas no declarado: entra por capacidad; dos gases
  PERFORM pg_temp.limpia();
  b := pg_temp.balones(2, f.t_oxi) || pg_temp.balones(2, f.t_nitro);
  g := pg_temp.guia(b);
  PERFORM pg_temp.ingreso(g, ARRAY[b[1], b[3]]);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 10 AND pg_temp.stock(f.nitro) = 5, 'gas no declarado: capacidad de cada cilindro');

  -- Sin capacidad: partes iguales, sin dividir entre cero
  PERFORM pg_temp.limpia();
  b := pg_temp.balones(3, f.t_sin);
  g := pg_temp.guia(b, jsonb_build_object(f.oxi, 30));
  PERFORM pg_temp.limpia();
  j := pg_temp.ingreso(g, b[1:1]);
  PERFORM pg_temp.ok(j->>'error' IS NULL AND pg_temp.stock(f.oxi) = 10, 'sin capacidad: partes iguales');

  -- Reparto con decimales periodicos: el total cuadra al completar y repetir no rehace nada
  PERFORM pg_temp.limpia();
  b := pg_temp.balones(3, f.t_oxi);
  g := pg_temp.guia(b, jsonb_build_object(f.oxi, 10));
  PERFORM pg_temp.limpia();
  PERFORM pg_temp.ingreso(g, b[1:1]);
  PERFORM pg_temp.ok(bal_sincronizar_gas_retorno_planta(g)->'registro'->>'registrados' = '0', 'reparto con decimales: ajuste estable');
  PERFORM pg_temp.ingreso(g);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 10, 'reparto con decimales: total exacto');
END $$;

-- ---------- T3: compras ----------
DO $$
DECLARE f fx; b int[]; g int; j json; c1 int; c2 int; e text; d int; m int;
BEGIN
  SELECT * INTO f FROM fx;
  PERFORM pg_temp.limpia();
  b := pg_temp.balones(4, f.t_oxi); g := pg_temp.guia(b);
  -- Facturado antes de llegar (2) y luego llegan por partes
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 18), b[1:2]));
  PERFORM pg_temp.ok(pg_temp.cnt(g) = '4/0/2' AND pg_temp.stock(f.oxi) = 0, 'facturado sin llegar: no entra gas');
  PERFORM pg_temp.ok(com_obtener_compra(c1)->'registro'->'cabecera'->>'gas_retorno_planta' = 'PENDIENTE', 'aviso: pendiente');
  PERFORM pg_temp.ingreso(g, b[1:1]);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 9, 'llega 1 de 2 facturados: mitad de lo facturado');
  PERFORM pg_temp.ok(com_obtener_compra(c1)->'registro'->'cabecera'->>'gas_retorno_planta' = 'PARCIAL', 'aviso: parcial');
  -- Rechazos
  PERFORM pg_temp.ok(pg_temp.err(format('select pg_temp.compra(%s, %L, %L)', g, jsonb_build_object(f.oxi, 10), b[2:3])) LIKE '%F001%', 'cilindro con otra compra: rechaza y nombra la compra');
  PERFORM pg_temp.ok(pg_temp.err(format('select pg_temp.compra(%s, %L, %L)', g, jsonb_build_object(f.oxi, 10), '{}')) LIKE '%al menos un cilindro%', 'sin cilindros se rechaza');
  -- Segunda compra cubre b3; llega b3 y tambien b4, que no esta en el comprobante
  c2 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 8), b[3:3], b[3:4], true));
  PERFORM pg_temp.ok(pg_temp.cnt(g) = '4/3/3', 'segunda compra aceptada; llega uno no detallado');
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 9 + 8 + 10, 'gas: facturado + provisional del no detallado');
  PERFORM pg_temp.ok((SELECT id_comprobante_compra FROM doc_salida WHERE id = g) = c2, 'cabecera apunta a la ultima compra');
  -- Anular la primera no toca la segunda
  SELECT id INTO m FROM inv_movimiento WHERE id_documento_origen = c2 AND id_producto = f.oxi AND estado = 1
    AND id_tipo_documento_origen = pg_temp.op('TipoDocumentoRef','COMPRA');
  j := com_anular_compra(c1, f.usuario);
  PERFORM pg_temp.ok((j->>'eliminado')::boolean, 'anula la primera: ' || COALESCE(j->>'error',''));
  PERFORM pg_temp.ok(pg_temp.cnt(g) = '4/3/1' AND pg_temp.stock(f.oxi) = 10 + 8 + 10, 'libera solo sus cilindros; su gas vuelve a provisional');
  PERFORM pg_temp.ok((SELECT estado FROM inv_movimiento WHERE id = m) = 1, 'el movimiento de la otra compra no se toca');
  PERFORM pg_temp.ok((SELECT id_comprobante_compra FROM doc_salida WHERE id = g) = c2, 'cabecera conserva la compra vigente');
  -- Corregir cilindros: c2 pasa a cubrir b3 y b4
  j := com_asignar_cilindros_compra(c2, b[3:4], f.usuario);
  PERFORM pg_temp.ok(j->>'error' IS NULL AND pg_temp.cnt(g) = '4/3/2' AND pg_temp.stock(f.oxi) = 10 + 8, 'corregir cilindros ajusta el gas');
  PERFORM pg_temp.ok(com_asignar_cilindros_compra(c2, '{}', f.usuario)->>'error' IS NOT NULL AND pg_temp.cnt(g) = '4/3/2', 'no se puede dejar la compra sin cilindros');
  -- Editar lineas
  SELECT id INTO d FROM com_comprobante_compra_detalle WHERE id_comprobante = c2 AND estado = 1;
  PERFORM com_actualizar_compra_detalle(d, 20, NULL, f.usuario);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 10 + 20, 'editar cantidad ajusta el gas ingresado');
  -- Llego sin comprobante, se vendio casi todo y luego se factura por menos: el saldo final alcanza
  UPDATE pro_stock SET stock = 3 WHERE id_producto = f.oxi AND id_almacen = f.alm1;
  j := pg_temp.compra(g, jsonb_build_object(f.oxi, 9), b[1:1]);
  PERFORM pg_temp.ok(j->>'error' IS NULL AND pg_temp.stock(f.oxi) = 2, 'gas ya vendido: se permite si el saldo final alcanza');
  -- Saldo final negativo
  UPDATE pro_stock SET stock = 1 WHERE id_producto = f.oxi AND id_almacen = f.alm1;
  e := pg_temp.err(format('select com_actualizar_compra_detalle(%s, 5, NULL, %s)', d, f.usuario));
  PERFORM pg_temp.ok(e LIKE '%RVC OXIGENO%' AND e LIKE '%14%' AND pg_temp.stock(f.oxi) = 1, 'saldo final negativo: indica producto y faltante');
  -- Sin lineas de gas no hay cantidad facturada: los cilindros de la compra vuelven a su provisional (10 + 10)
  UPDATE pro_stock SET stock = 100 WHERE id_producto = f.oxi AND id_almacen = f.alm1;
  PERFORM com_eliminar_compra_detalle(d, f.usuario);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 100 - 20 + 20 AND pg_temp.cnt(g) = '4/3/3', 'quitar la linea de gas deja el provisional');
  PERFORM com_crear_compra_detalle(c2, f.oxi, 7, 2, NULL, NULL, pg_temp.op('UnidadMedida','MT3'), NULL, f.usuario);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 87, 'agregar linea de gas reemplaza el provisional');
  -- Repetir el ajuste no rehace movimientos
  PERFORM pg_temp.ok(bal_sincronizar_gas_retorno_planta(g)->'registro'->>'registrados' = '0', 'ajuste repetido: sin cambios');
  -- b3 y b4 ingresaron con c2: anularla retira sus 7, salvo que ya se hayan vendido
  UPDATE pro_stock SET stock = 6 WHERE id_producto = f.oxi AND id_almacen = f.alm1;
  e := pg_temp.err(format('select com_anular_compra(%s, %s)', c2, f.usuario));
  PERFORM pg_temp.ok(e LIKE '%RVC OXIGENO%faltan 1%' AND pg_temp.stock(f.oxi) = 6 AND pg_temp.cnt(g) = '4/3/3', 'anular con el gas ya vendido se rechaza: ' || COALESCE(e,''));
  UPDATE pro_stock SET stock = 100 WHERE id_producto = f.oxi AND id_almacen = f.alm1;
  j := com_anular_compra(c2, f.usuario);
  PERFORM pg_temp.ok((j->>'eliminado')::boolean AND pg_temp.stock(f.oxi) = 93 AND pg_temp.cnt(g) = '4/1/1', 'anular retira lo que ingreso con esa compra: ' || COALESCE(j->>'error',''));

  -- Llamada antigua: sin listas = toda la guia
  PERFORM pg_temp.limpia();
  b := pg_temp.balones(2, f.t_oxi); g := pg_temp.guia(b);
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 19), NULL, NULL, true));
  PERFORM pg_temp.ok(pg_temp.cnt(g) = '2/2/2' AND pg_temp.stock(f.oxi) = 19, 'sin listas: cubre e ingresa toda la guia');
  PERFORM pg_temp.ok(com_obtener_compra(c1)->'registro'->'cabecera'->>'gas_retorno_planta' = 'INGRESADO', 'aviso: ingresado');
  PERFORM pg_temp.ok(json_array_length(com_obtener_compra(c1)->'registro'->'cilindros') = 2, 'la compra lista sus cilindros');
  PERFORM pg_temp.ok(pg_temp.err(format('select pg_temp.compra(%s, %L)', g, jsonb_build_object(f.oxi, 1))) LIKE '%ya tienen%comprobante%', 'guia cubierta: no admite otra compra');
END $$;

-- ---------- T4: consultas ----------
DO $$
DECLARE f fx; b int[]; g int; c1 int; c2 int; r json; e text;
BEGIN
  SELECT * INTO f FROM fx;
  b := pg_temp.balones(2, f.t_oxi); g := pg_temp.guia(b);
  CREATE FUNCTION pg_temp.en(p_guia int, p_filtro text) RETURNS boolean LANGUAGE sql AS $q$
    SELECT EXISTS (SELECT 1 FROM json_array_elements(
      doc_listar_salidas(p_limite => 500, p_codigo_tipo_orden => 'RECARGA_PLANTA_EXTERNA', p_avance_recarga => p_filtro)->'registros') x
      WHERE (x->>'id')::int = p_guia) $q$;
  PERFORM pg_temp.ok(pg_temp.en(g,'FALTAN_CILINDROS') AND pg_temp.en(g,'FALTA_COMPROBANTE') AND NOT pg_temp.en(g,'COMPLETA'), 'filtros: nada llego');
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[1:1], b[1:2], true));
  PERFORM pg_temp.ok(NOT pg_temp.en(g,'FALTAN_CILINDROS') AND pg_temp.en(g,'FALTA_COMPROBANTE') AND NOT pg_temp.en(g,'COMPLETA'), 'filtros: falta comprobante');
  r := doc_obtener_salida(g)->'registro';
  PERFORM pg_temp.ok((r->>'total_cilindros')::int = 2 AND (r->>'total_llegados')::int = 2 AND (r->>'total_con_comprobante')::int = 1, 'contadores del detalle');
  PERFORM pg_temp.ok((r->'detalle'->0->>'llego')::boolean AND (r->'detalle'->0->>'id_comprobante_compra')::int = c1
    AND r->'detalle'->0->>'comprobante_compra' LIKE 'F001-%' AND r->'detalle'->1->>'id_comprobante_compra' IS NULL, 'situacion por cilindro');
  c2 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[2:2]));
  PERFORM pg_temp.ok(pg_temp.en(g,'COMPLETA') AND NOT pg_temp.en(g,'FALTA_COMPROBANTE'), 'filtros: completa');
  PERFORM pg_temp.ok(json_array_length(doc_obtener_salida(g)->'registro'->'compras') = 2, 'detalle lista las dos compras');
  e := doc_anular_salida(g, 'x', f.usuario)->>'error';
  PERFORM pg_temp.ok(e LIKE '%' || (SELECT numero FROM com_comprobante_compra WHERE id = c1) || '%'
    AND e LIKE '%' || (SELECT numero FROM com_comprobante_compra WHERE id = c2) || '%', 'anular guia: nombra las dos compras');
  PERFORM com_anular_compra(c1, f.usuario); PERFORM com_anular_compra(c2, f.usuario);
  e := doc_anular_salida(g, 'x', f.usuario)->>'error';
  PERFORM pg_temp.ok(e IS NULL AND NOT EXISTS (SELECT 1 FROM doc_salida_detalle WHERE id_doc_salida = g AND fecha_llegada IS NOT NULL), 'anular guia limpia los ingresos: ' || COALESCE(e,''));
END $$;

-- ---------- T5: gas anotado al llegar sin comprobante; la compra siguiente solo se asocia ----------
CREATE FUNCTION pg_temp.movs(p_prod int) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(':', id, estado, cantidad), ',' ORDER BY id) FROM inv_movimiento WHERE id_producto = p_prod $$;
CREATE FUNCTION pg_temp.gas(p_pares numeric[]) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_agg(jsonb_build_object('id_balon', p_pares[i]::int, 'cantidad', p_pares[i + 1]))
  FROM generate_series(1, cardinality(p_pares), 2) i $$;
DO $$
DECLARE f fx; b int[]; g int; j json; c1 int; c2 int; c3 int; m text; e text; d int; v_lb int; t_lb int;
BEGIN
  SELECT * INTO f FROM fx;
  PERFORM pg_temp.limpia();
  b := pg_temp.balones(4, f.t_oxi); g := pg_temp.guia(b);
  -- La factura cubre b1; llegan b1 y b2, y b2 trae 9.5
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[1:1], b[1:2], true, NULL, pg_temp.gas(ARRAY[b[2], 9.5])));
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 19.5, 'llego sin comprobante: entra la cantidad anotada');
  PERFORM pg_temp.ok((SELECT (x->>'cantidad_gas_llegada')::numeric FROM json_array_elements(doc_obtener_salida(g)->'registro'->'detalle') x
    WHERE (x->>'id_balon')::int = b[2]) = 9.5, 'la guia devuelve la cantidad anotada');
  PERFORM pg_temp.ok((SELECT cantidad_gas_llegada FROM doc_salida_detalle WHERE id_doc_salida = g AND id_balon = b[1]) IS NULL, 'con comprobante no se anota cantidad');
  -- La segunda factura de b2 solo asocia: ni stock ni movimientos cambian
  m := pg_temp.movs(f.oxi);
  c2 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 9.5), b[2:2]));
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 19.5 AND pg_temp.movs(f.oxi) = m AND pg_temp.cnt(g) = '4/2/2', 'segunda compra: solo asocia el comprobante, sin movimientos');
  PERFORM pg_temp.ok(com_obtener_compra(c2)->'registro'->'cabecera'->>'gas_retorno_planta' = 'INGRESADO', 'la compra figura con su gas ingresado');
  -- Lo que ya entro no se puede cambiar en la factura: solo el precio
  SELECT id INTO d FROM com_comprobante_compra_detalle WHERE id_comprobante = c2 AND estado = 1;
  e := com_actualizar_compra_detalle(d, 8, NULL, f.usuario)->>'error';
  PERFORM pg_temp.ok(e LIKE '%RVC OXIGENO%9.5 MT3%' AND (SELECT cantidad FROM com_comprobante_compra_detalle WHERE id = d) = 9.5, 'gas ya ingresado: no se cambia la cantidad: ' || COALESCE(e,''));
  e := pg_temp.err(format('select com_eliminar_compra_detalle(%s, %s)', d, f.usuario));
  PERFORM pg_temp.ok(e LIKE '%9.5 MT3%' AND (SELECT estado FROM com_comprobante_compra_detalle WHERE id = d) = 1, 'gas ya ingresado: no se quita la linea');
  e := pg_temp.err(format('select com_crear_compra_detalle(%s, %s, 1, 2, NULL, NULL, NULL, NULL, %s)', c2, f.oxi, f.usuario));
  PERFORM pg_temp.ok(e LIKE '%9.5 MT3%' AND (SELECT count(*) FROM com_comprobante_compra_detalle WHERE id_comprobante = c2 AND estado = 1) = 1, 'gas ya ingresado: no se agrega otra linea del mismo gas');
  PERFORM pg_temp.ok(com_crear_compra_detalle(c2, f.nitro, 1, 2, NULL, NULL, NULL, NULL, f.usuario)->>'error' IS NULL, 'otro producto si se puede agregar');
  j := com_actualizar_compra_detalle(d, 9.5, 3, f.usuario);
  PERFORM pg_temp.ok(j->>'error' IS NULL AND pg_temp.movs(f.oxi) = m AND (SELECT importe FROM com_comprobante_compra_detalle WHERE id = d) = 28.5, 'el precio si se puede cambiar, sin mover gas');
  PERFORM pg_temp.ok((SELECT (x->>'cantidad_bloqueada')::boolean AND (x->>'gas_ya_ingresado')::numeric = 9.5
    FROM json_array_elements(com_obtener_compra(c2)->'registro'->'detalle') x WHERE (x->>'id')::int = d), 'la compra informa la cantidad bloqueada');
  PERFORM pg_temp.ok((SELECT NOT bool_or((x->>'cantidad_bloqueada')::boolean)
    FROM json_array_elements(com_obtener_compra(c1)->'registro'->'detalle') x), 'la primera compra no queda bloqueada');
  UPDATE pro_stock SET stock = 0 WHERE id_producto = f.oxi AND id_almacen = f.alm1;
  j := com_anular_compra(c2, f.usuario);
  PERFORM pg_temp.ok((j->>'eliminado')::boolean AND pg_temp.movs(f.oxi) = m AND pg_temp.cnt(g) = '4/2/1', 'anular la factura libera el cilindro sin mover gas, aunque ya se vendio: ' || COALESCE(j->>'error',''));
  -- Factura mixta: b2 (ya entro con 9.5), b3 llega ahora y b4 sigue en planta
  PERFORM pg_temp.limpia();
  e := pg_temp.err(format('select pg_temp.compra(%s, %L, %L)', g, jsonb_build_object(f.oxi, 9.5), b[2:4]));
  PERFORM pg_temp.ok(e LIKE '%9.5 MT3%' AND pg_temp.cnt(g) = '4/2/1', 'factura mixta: debe superar lo que ya entro: ' || COALESCE(e,''));
  e := pg_temp.err(format('select pg_temp.compra(%s, %L, %L)', g, jsonb_build_object(f.oxi, 30), b[2:4]));
  PERFORM pg_temp.ok(e LIKE '%29.5 MT3%' AND pg_temp.cnt(g) = '4/2/1', 'factura mixta: lo que falta no pasa de la capacidad: ' || COALESCE(e,''));
  c3 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 29.5), b[2:4], b[3:3], true));
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 10 AND pg_temp.movs(f.oxi) LIKE m || ',%', 'factura mixta: entra solo el que llega ahora');
  PERFORM pg_temp.ingreso(g, b[4:4]);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 20 AND pg_temp.movs(f.oxi) LIKE m || ',%', 'al llegar el ultimo entra el resto de la factura');
  PERFORM pg_temp.ok(bal_sincronizar_gas_retorno_planta(g)->'registro'->>'registrados' = '0', 'gas anotado: ajuste repetido sin cambios');

  -- Dos lineas del mismo gas: lo que ya entro se descuenta una sola vez
  PERFORM pg_temp.limpia();
  b := pg_temp.balones(2, f.t_oxi); g := pg_temp.guia(b);
  PERFORM pg_temp.ingreso(g, b[1:1], NULL, NULL, NULL, pg_temp.gas(ARRAY[b[1], 7]));
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[1:2]));
  PERFORM com_crear_compra_detalle(c1, f.oxi, 7, 2, NULL, NULL, pg_temp.op('UnidadMedida','MT3'), NULL, f.usuario);
  PERFORM pg_temp.ingreso(g, b[2:2]);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 17, 'dos lineas del mismo gas: total = facturado');
  -- Al crear: con otra cantidad o sin la linea de ese gas se rechaza y no queda nada guardado
  PERFORM pg_temp.limpia();
  b := pg_temp.balones(2, f.t_oxi); g := pg_temp.guia(b);
  PERFORM pg_temp.ingreso(g, b[1:1], NULL, NULL, NULL, pg_temp.gas(ARRAY[b[1], 7]));
  FOREACH e IN ARRAY ARRAY[jsonb_build_object(f.oxi, 5), jsonb_build_object(f.oxi, 11231), jsonb_build_object(f.nitro, 7)]::text[] LOOP
    PERFORM pg_temp.ok(pg_temp.err(format('select pg_temp.compra(%s, %L, %L)', g, e, b[1:1])) LIKE '%RVC OXIGENO%7 MT3%'
      AND pg_temp.stock(f.oxi) = 7 AND pg_temp.cnt(g) = '2/1/0', 'crear con ' || e || ' se rechaza');
  END LOOP;
  -- Corregir cilindros: la cantidad de la linea pasa a lo que ya ingreso
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[2:2]));
  m := pg_temp.movs(f.oxi);
  j := com_asignar_cilindros_compra(c1, b[1:1], f.usuario);
  PERFORM pg_temp.ok(j->>'error' IS NULL AND (SELECT cantidad = 7 AND importe = 14 FROM com_comprobante_compra_detalle WHERE id_comprobante = c1 AND estado = 1)
    AND (j->'registro'->'cabecera'->>'total_importe')::numeric = 14 AND pg_temp.movs(f.oxi) = m, 'corregir cilindros: la cantidad pasa a lo ya ingresado, sin mover gas');
  c2 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.nitro, 3), b[2:2]));
  PERFORM com_asignar_cilindros_compra(c1, b[1:1], f.usuario);
  PERFORM com_anular_compra(c1, f.usuario);
  e := pg_temp.err(format('select com_asignar_cilindros_compra(%s, %L, %s)', c2, b[1:1], f.usuario));
  PERFORM pg_temp.ok(e LIKE '%RVC OXIGENO%7 MT3%' AND pg_temp.cnt(g) = '2/1/1', 'corregir cilindros sin linea de ese gas: lo explica');

  -- Con gas declarado en la guia: lo anotado manda para ese cilindro; el otro sigue con lo declarado
  b := pg_temp.balones(2, f.t_oxi); g := pg_temp.guia(b, jsonb_build_object(f.oxi, 18));
  PERFORM pg_temp.limpia();
  PERFORM pg_temp.ingreso(g, b, NULL, NULL, NULL, pg_temp.gas(ARRAY[b[1], 8]));
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 8 + 9, 'lo anotado reemplaza lo declarado solo en su cilindro');

  -- Capacidad en otra unidad: se convierte a la del producto
  v_lb := pg_temp.op('UnidadMedida','KG');
  UPDATE pro_producto SET factor_kg_m3 = 0.7 WHERE id = f.oxi;
  INSERT INTO bal_tipo_balon(nombre, id_gas, capacidad, id_unidad_medida) VALUES ('RVC OXI KG', f.oxi, 10, v_lb) RETURNING id INTO t_lb;
  PERFORM pg_temp.limpia();
  b := pg_temp.balones(1, t_lb); g := pg_temp.guia(b);
  PERFORM pg_temp.ingreso(g, b, NULL, NULL, NULL, pg_temp.gas(ARRAY[b[1], 9]));
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 6.3, 'la cantidad se convierte a la unidad del producto');
  -- La factura puede venir en la otra unidad: se compara ya convertida
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 6.3), b));
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 6.3, 'cantidad igual en otra unidad: se acepta');

  -- Rechazos
  b := pg_temp.balones(2, f.t_oxi) || pg_temp.balones(1, f.t_sin); g := pg_temp.guia(b);
  e := pg_temp.ingreso(g, b[1:1], NULL, NULL, NULL, pg_temp.gas(ARRAY[b[1], 10.5]))->>'error';
  PERFORM pg_temp.ok(e LIKE '%' || (SELECT codigo_balon FROM bal_balon WHERE id = b[1]) || '%10%' AND pg_temp.cnt(g) = '3/0/0', 'mas que la capacidad se rechaza: ' || COALESCE(e,''));
  PERFORM pg_temp.ok(pg_temp.ingreso(g, b[1:1], NULL, NULL, NULL, pg_temp.gas(ARRAY[b[1], 0]))->>'error' IS NOT NULL, 'cantidad cero se rechaza');
  PERFORM pg_temp.ok(pg_temp.ingreso(g, b[1:1], NULL, NULL, NULL, pg_temp.gas(ARRAY[b[2], 5]))->>'error' IS NOT NULL, 'cantidad de un cilindro que no llega se rechaza');
  PERFORM pg_temp.ok(pg_temp.ingreso(g, b[3:3], NULL, NULL, NULL, pg_temp.gas(ARRAY[b[3], 5]))->>'error' LIKE '%capacidad%', 'cilindro sin capacidad: lo explica');
  -- Anular la guia limpia lo anotado
  PERFORM pg_temp.ingreso(g, b[1:1], NULL, NULL, NULL, pg_temp.gas(ARRAY[b[1], 5]));
  e := doc_anular_salida(g, 'x', f.usuario)->>'error';
  PERFORM pg_temp.ok(e IS NULL AND NOT EXISTS (SELECT 1 FROM doc_salida_detalle WHERE id_doc_salida = g AND cantidad_gas_llegada IS NOT NULL), 'anular guia limpia la cantidad: ' || COALESCE(e,''));
END $$;

-- ---------- T6: anular una compra retira lo que ingresó con ella ----------
CREATE FUNCTION pg_temp.ficha(p_balones int[]) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(':', id, id_estado_balon, COALESCE(id_almacen, 0), COALESCE(id_cliente_ubicacion, 0)), ',' ORDER BY id)
  FROM bal_balon WHERE id = ANY (p_balones) $$;
DO $$
DECLARE f fx; b int[]; g int; j json; c1 int; c2 int; e text; en_planta text; r record;
BEGIN
  SELECT * INTO f FROM fx;
  -- Guía completa en una compra: todo vuelve a como estaba en planta
  b := pg_temp.balones(3, f.t_oxi); g := pg_temp.guia(b); PERFORM pg_temp.limpia();
  en_planta := pg_temp.ficha(b);
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 28), NULL, NULL, true));
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 28 AND pg_temp.cnt(g) = '3/3/3', 'anular: parte de una compra con todo ingresado');
  j := com_anular_compra(c1, f.usuario);
  PERFORM pg_temp.ok((j->>'eliminado')::boolean AND pg_temp.stock(f.oxi) = 0, 'anular: sale el gas que entro con la compra: ' || COALESCE(j->>'error',''));
  PERFORM pg_temp.ok(pg_temp.ficha(b) = en_planta AND pg_temp.cnt(g) = '3/0/0', 'anular: los cilindros vuelven a recarga externa');
  PERFORM pg_temp.ok(NOT EXISTS (SELECT 1 FROM doc_salida_detalle WHERE id_doc_salida = g AND (fecha_llegada IS NOT NULL OR id_almacen_llegada IS NOT NULL
    OR id_comprobante_compra IS NOT NULL OR id_compra_ingreso IS NOT NULL)), 'anular: no quedan datos de ingreso por cilindro');
  SELECT * INTO r FROM doc_salida WHERE id = g;
  PERFORM pg_temp.ok(r.fecha_llegada_almacen IS NULL AND r.fecha_retorno IS NULL AND r.id_almacen_retorno IS NULL AND r.id_comprobante_compra IS NULL, 'anular: la guia queda sin ingreso');
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 27), NULL, NULL, true));
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 27 AND pg_temp.cnt(g) = '3/3/3', 'anular: se puede registrar de nuevo la compra correcta');

  -- También sale el que llegó con la compra sin estar en ella; lo ingresado desde la guía se queda
  b := pg_temp.balones(4, f.t_oxi); g := pg_temp.guia(b); PERFORM pg_temp.limpia();
  PERFORM pg_temp.ingreso(g, b[4:4], NULL, NULL, NULL, pg_temp.gas(ARRAY[b[4], 6]));
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 16), ARRAY[b[1], b[4]], b[1:2], true, NULL, pg_temp.gas(ARRAY[b[2], 9])));
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 6 + 10 + 9 AND pg_temp.cnt(g) = '4/3/2', 'anular: parte de una compra mixta');
  j := com_anular_compra(c1, f.usuario);
  PERFORM pg_temp.ok((j->>'eliminado')::boolean AND pg_temp.stock(f.oxi) = 6 AND pg_temp.cnt(g) = '4/1/0', 'anular: lo que ingreso antes desde la guia se queda: ' || COALESCE(j->>'error',''));
  PERFORM pg_temp.ok(pg_temp.estado(b[4]) = 'DISPONIBLE' AND pg_temp.estado(b[1]) = 'EN_RECARGA_EXTERNA' AND pg_temp.estado(b[2]) = 'EN_RECARGA_EXTERNA'
    AND (SELECT cantidad_gas_llegada FROM doc_salida_detalle WHERE id_doc_salida = g AND id_balon = b[2]) IS NULL, 'anular: solo vuelven los que llegaron con la compra');
  PERFORM pg_temp.ok((SELECT fecha_llegada_almacen FROM doc_salida WHERE id = g) = CURRENT_DATE - 3, 'anular: la guia conserva el ingreso que sigue vigente');

  -- Uno que llegó con c1 y ya facturó c2 se queda mientras c2 siga activa
  b := pg_temp.balones(2, f.t_oxi); g := pg_temp.guia(b); PERFORM pg_temp.limpia();
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[1:1], b[1:2], true, NULL, pg_temp.gas(ARRAY[b[2], 9])));
  c2 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 9), b[2:2]));
  PERFORM com_anular_compra(c1, f.usuario);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 9 AND pg_temp.cnt(g) = '2/1/1' AND pg_temp.estado(b[2]) = 'DISPONIBLE', 'anular: no toca lo que ya cubre otra compra activa');
  PERFORM com_anular_compra(c2, f.usuario);
  PERFORM pg_temp.ok(pg_temp.stock(f.oxi) = 0 AND pg_temp.cnt(g) = '2/0/0' AND pg_temp.estado(b[2]) = 'EN_RECARGA_EXTERNA', 'anular: al anular tambien la otra, sale');

  -- Un cilindro que ya salió del almacén no se puede devolver a la planta: se rechaza y nada cambia
  b := pg_temp.balones(2, f.t_oxi); g := pg_temp.guia(b); PERFORM pg_temp.limpia();
  c1 := pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 20), NULL, NULL, true));
  j := inv_registrar_movimiento(p_naturaleza => 'BALON', p_codigo_tipo_movimiento => 'SALIDA_ENTREGA_CLIENTE', p_fecha => LOCALTIMESTAMP,
    p_id_balon => b[2], p_cantidad => 1, p_id_almacen_origen => f.alm1, p_id_cliente => f.cliente, p_id_usuario_auditoria => f.usuario);
  PERFORM pg_temp.ok(j->>'error' IS NULL, 'anular: cilindro entregado a un cliente: ' || COALESCE(j->>'error',''));
  e := pg_temp.err(format('select com_anular_compra(%s, %s)', c1, f.usuario));
  PERFORM pg_temp.ok(e LIKE 'No se puede anular%' || (SELECT codigo_balon FROM bal_balon WHERE id = b[2]) || '%', 'anular: rechaza y nombra el cilindro: ' || COALESCE(e,''));
  PERFORM pg_temp.ok((SELECT estado FROM com_comprobante_compra WHERE id = c1) = 1 AND pg_temp.stock(f.oxi) = 20 AND pg_temp.cnt(g) = '2/2/2', 'anular: el rechazo no cambia nada');
  -- Aunque ya haya vuelto: el que está en almacén es otro ingreso
  PERFORM inv_registrar_movimiento(p_naturaleza => 'BALON', p_codigo_tipo_movimiento => 'ENTRADA_DEVOLUCION', p_fecha => LOCALTIMESTAMP,
    p_id_balon => b[2], p_cantidad => 1, p_id_almacen_destino => f.alm1, p_id_cliente => f.cliente, p_id_usuario_auditoria => f.usuario);
  PERFORM pg_temp.ok(pg_temp.estado(b[2]) = 'DISPONIBLE' AND pg_temp.err(format('select com_anular_compra(%s, %s)', c1, f.usuario)) LIKE 'No se puede anular%', 'anular: tampoco si salio y volvio');
END $$;

-- ---------- Reparto activo de la guía ----------
CREATE FUNCTION pg_temp.reparto(p_guia int, p_estado text, p_tipo text DEFAULT 'REPARTO') RETURNS int LANGUAGE plpgsql AS $$
DECLARE v int; f fx; t int;
BEGIN
  SELECT * INTO f FROM fx;
  SELECT id_trabajador INTO t FROM auth_usuarios WHERE id = f.usuario;
  IF t IS NULL THEN
    INSERT INTO tra_trabajadores(nombres) VALUES ('RVC CHOFER') RETURNING id INTO t;
    UPDATE auth_usuarios SET id_trabajador = t WHERE id = f.usuario;
  END IF;
  INSERT INTO age_actividad(titulo, fecha_programada, id_tipo_actividad, id_prioridad, id_estado_actividad, id_doc_salida, id_trabajador_responsable, id_cliente)
  VALUES ('RVC', CURRENT_DATE, pg_temp.op('TipoActividad', p_tipo), pg_temp.op('PrioridadActividad','MEDIA'),
          pg_temp.op('EstadoActividad', p_estado), p_guia, t, f.prov) RETURNING id INTO v;
  INSERT INTO age_actividad_item(id_actividad, item, id_balon, id_estado_verificacion_salida, id_estado_verificacion_llegada)
  SELECT v, d.item, d.id_balon, pg_temp.op('EstadoVerificacionItem','OK'), pg_temp.op('EstadoVerificacionItem','OK')
  FROM doc_salida_detalle d WHERE d.id_doc_salida = p_guia AND d.id_balon IS NOT NULL;
  RETURN v;
END $$;
DO $$
DECLARE f fx; b int[]; g int; a int; e text; n int; s numeric; d json;
BEGIN
  SELECT * INTO f FROM fx;
  b := pg_temp.balones(3, f.t_oxi); g := pg_temp.guia(b);
  PERFORM pg_temp.limpia();

  d := doc_obtener_salida(g)->'registro';
  PERFORM pg_temp.ok(d->>'id_reparto_activo' IS NULL, 'guia sin reparto: no hay aviso');
  PERFORM pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[1:1], b[1:1], true));
  PERFORM pg_temp.ok(pg_temp.cnt(g) = '3/1/1', 'guia sin reparto: la compra se guarda normal');

  -- Pendiente y en ruta bloquean, sin guardar nada
  a := pg_temp.reparto(g, 'PENDIENTE');
  d := doc_obtener_salida(g)->'registro';
  PERFORM pg_temp.ok((d->>'id_reparto_activo')::int = a AND d->>'estado_reparto_activo' = 'PENDIENTE', 'la guia informa su reparto activo');
  SELECT count(*) INTO n FROM com_comprobante_compra; s := pg_temp.stock(f.oxi);
  e := pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[2:2], b[2:2], true)->>'error';
  PERFORM pg_temp.ok(e LIKE '%' || (SELECT numero FROM doc_salida WHERE id = g) || '%reparto #' || a || '%' AND e LIKE '%pendiente%', 'reparto pendiente: no se guarda la compra: ' || COALESCE(e,''));
  PERFORM pg_temp.ok((SELECT count(*) FROM com_comprobante_compra) = n AND pg_temp.stock(f.oxi) = s AND pg_temp.cnt(g) = '3/1/1', 'reparto activo: nada cambia');

  e := pg_temp.ingreso(g, b[2:2])->>'error';
  PERFORM pg_temp.ok(e LIKE '%reparto #' || a || '%' AND pg_temp.cnt(g) = '3/1/1' AND pg_temp.estado(b[2]) = 'EN_RECARGA_EXTERNA', 'reparto activo: tampoco se registra el ingreso: ' || COALESCE(e,''));

  e := age_iniciar_entrega(a, f.usuario)->>'error';
  PERFORM pg_temp.ok(e IS NULL AND pg_temp.estado(b[2]) = 'EN_RECARGA_EXTERNA' AND pg_temp.estado(b[1]) = 'DISPONIBLE', 'reparto de recarga: se inicia sin mover la custodia: ' || COALESCE(e,''));
  e := pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[2:2])->>'error';
  PERFORM pg_temp.ok(e LIKE '%en ruta%', 'reparto en ruta: no se guarda la compra');

  e := age_culminar_entrega(a, f.usuario)->>'error';
  PERFORM pg_temp.ok(e IS NULL AND pg_temp.estado(b[2]) = 'EN_RECARGA_EXTERNA' AND pg_temp.estado(b[1]) = 'DISPONIBLE', 'reparto de recarga: se culmina y los cilindros siguen en planta: ' || COALESCE(e,''));
  PERFORM pg_temp.ok(doc_obtener_salida(g)->'registro'->>'id_reparto_activo' IS NULL, 'reparto terminado: ya no avisa');
  PERFORM pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[2:2], b[2:2], true));
  PERFORM pg_temp.ok(pg_temp.cnt(g) = '3/2/2' AND pg_temp.stock(f.oxi) = s + 10, 'reparto terminado: la compra se guarda e ingresa');

  -- Cancelado, eliminado u otro tipo de actividad no bloquean
  b := pg_temp.balones(3, f.t_oxi); g := pg_temp.guia(b);
  PERFORM pg_temp.reparto(g, 'CANCELADA');
  PERFORM pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[1:1]));
  PERFORM pg_temp.reparto(g, 'PENDIENTE', 'OTROS');
  PERFORM pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[2:2]));
  a := pg_temp.reparto(g, 'PENDIENTE');
  UPDATE age_actividad SET estado = 0 WHERE id = a;
  PERFORM pg_temp.idc(pg_temp.compra(g, jsonb_build_object(f.oxi, 10), b[3:3]));
  PERFORM pg_temp.ok(pg_temp.cnt(g) = '3/0/3', 'cancelado, eliminado u otra actividad: no bloquean');

  -- Un reparto que no es de recarga sigue exigiendo su estado de cilindro
  b := pg_temp.balones(1, f.t_oxi); g := pg_temp.guia(b); a := pg_temp.reparto(g, 'PENDIENTE');
  UPDATE doc_salida SET id_tipo_orden = pg_temp.op('TipoOrdenSalida','ORDEN_SALIDA_VENTA') WHERE id = g;
  PERFORM pg_temp.ok(age_iniciar_entrega(a, f.usuario)->>'error' LIKE '%PENDIENTE_ENVIO%', 'reparto de venta: sin cambios');
END $$;

SELECT count(*) || ' comprobaciones OK' FROM rvc_results;
ROLLBACK;
