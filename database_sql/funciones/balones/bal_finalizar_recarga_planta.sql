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
