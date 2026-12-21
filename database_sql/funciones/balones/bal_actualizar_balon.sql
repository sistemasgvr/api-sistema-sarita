-- Actualiza balon. Con p_cambio_manual (ficha del cilindro) un cambio de estado exige
-- comentario, cliente si pasa a PRESTADO_CLIENTE / EN_PODER_CLIENTE, y queda en el historial.
DROP FUNCTION IF EXISTS public.bal_actualizar_balon (
  p_id integer,
  p_codigo_balon character varying,
  p_libro_cilindro character varying,
  p_pagina_libro integer,
  p_fecha_registro date,
  p_id_almacen integer,
  p_id_cliente_ubicacion integer,
  p_id_propietario integer,
  p_id_cliente_propietario integer,
  p_id_referencia integer,
  p_id_tipo_balon integer,
  p_id_producto_gas integer,
  p_id_estado_balon integer,
  p_fecha_ultima_prueba_hidrostatica date,
  p_vigencia_prueba_hidrostatica_anios integer,
  p_fecha_proxima_prueba_hidrostatica date,
  p_fecha_fabricacion date,
  p_numero_recepcion character varying,
  p_presion_actual numeric,
  p_observacion character varying,
  p_numero_serie character varying,
  p_id_marca_cilindro integer,
  p_id_organo_inspector integer,
  p_organo_inspector_no_aplica boolean,
  p_anio_fabricacion smallint,
  p_mes_fabricacion smallint,
  p_id_planta integer,
  p_tipo_valvula character varying,
  p_peso_aproximado_kg numeric,
  p_sello_inspeccion character varying,
  p_id_usuario_auditoria integer
);

CREATE OR REPLACE FUNCTION public.bal_actualizar_balon (
  p_id integer,
  p_codigo_balon character varying DEFAULT NULL::character varying,
  p_libro_cilindro character varying DEFAULT NULL::character varying,
  p_pagina_libro integer DEFAULT NULL::integer,
  p_fecha_registro date DEFAULT NULL::date,
  p_id_almacen integer DEFAULT NULL::integer,
  p_id_cliente_ubicacion integer DEFAULT NULL::integer,
  p_id_propietario integer DEFAULT NULL::integer,
  p_id_cliente_propietario integer DEFAULT NULL::integer,
  p_id_referencia integer DEFAULT NULL::integer,
  p_id_tipo_balon integer DEFAULT NULL::integer,
  p_id_producto_gas integer DEFAULT NULL::integer,
  p_id_estado_balon integer DEFAULT NULL::integer,
  p_fecha_ultima_prueba_hidrostatica date DEFAULT NULL::date,
  p_vigencia_prueba_hidrostatica_anios integer DEFAULT NULL::integer,
  p_fecha_proxima_prueba_hidrostatica date DEFAULT NULL::date,
  p_fecha_fabricacion date DEFAULT NULL::date,
  p_numero_recepcion character varying DEFAULT NULL::character varying,
  p_presion_actual numeric DEFAULT NULL::numeric,
  p_observacion character varying DEFAULT NULL::character varying,
  p_numero_serie character varying DEFAULT NULL::character varying,
  p_id_marca_cilindro integer DEFAULT NULL::integer,
  p_id_organo_inspector integer DEFAULT NULL::integer,
  p_organo_inspector_no_aplica boolean DEFAULT NULL::boolean,
  p_anio_fabricacion smallint DEFAULT NULL::smallint,
  p_mes_fabricacion smallint DEFAULT NULL::smallint,
  p_id_planta integer DEFAULT NULL::integer,
  p_tipo_valvula character varying DEFAULT NULL::character varying,
  p_peso_aproximado_kg numeric DEFAULT NULL::numeric,
  p_sello_inspeccion character varying DEFAULT NULL::character varying,
  p_id_usuario_auditoria integer DEFAULT NULL::integer,
  p_motivo_cambio_estado character varying DEFAULT NULL::character varying,
  p_cambio_manual boolean DEFAULT false
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_codigo VARCHAR;
    v_numero_serie VARCHAR;
    v_anio_fabricacion SMALLINT;
    v_mes_fabricacion SMALLINT;
    v_fecha_fabricacion DATE;
    v_fecha_ultima_ph DATE;
    v_vigencia_ph INTEGER;
    v_fecha_proxima_ph DATE;
    v_id_tipo_balon INTEGER;
    v_tiene_historial_ph BOOLEAN;
    v_id_propietario INTEGER;
    v_prop_nombre VARCHAR;
    v_id_planta INTEGER;
    v_id_cliente_propietario INTEGER;
    v_prop_nombre_anterior VARCHAR;
    v_liberar_ubicacion BOOLEAN := FALSE;
    v_id_estado_anterior INTEGER;
    v_estado_nuevo_nombre VARCHAR;
    v_cambia_estado BOOLEAN := FALSE;
    v_motivo VARCHAR;
    v_pendientes JSON;
    v_resumen_pendientes TEXT;
BEGIN
    SET TIME ZONE 'America/Lima';

    IF p_mes_fabricacion IS NOT NULL AND (p_mes_fabricacion < 1 OR p_mes_fabricacion > 12) THEN
        RETURN json_build_object('error', 'El mes de fabricación debe estar entre 1 y 12', 'registro', NULL);
    END IF;

    IF p_id_planta IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM cli_clientes WHERE id = p_id_planta AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'La planta / proveedor indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    v_codigo := NULLIF(TRIM(p_codigo_balon), '');

    IF v_codigo IS NOT NULL AND EXISTS (
        SELECT 1 FROM bal_balon
        WHERE LOWER(TRIM(codigo_balon)) = LOWER(v_codigo) AND id <> p_id
    ) THEN
        RETURN json_build_object('error', 'Ya existe otro balón con el código ' || v_codigo, 'registro', NULL);
    END IF;

    SELECT
        COALESCE(p_anio_fabricacion, anio_fabricacion),
        COALESCE(p_mes_fabricacion, mes_fabricacion),
        COALESCE(p_fecha_fabricacion, fecha_fabricacion),
        COALESCE(p_fecha_ultima_prueba_hidrostatica, fecha_ultima_prueba_hidrostatica),
        COALESCE(p_vigencia_prueba_hidrostatica_anios, vigencia_prueba_hidrostatica_anios, 5),
        COALESCE(p_id_tipo_balon, id_tipo_balon),
        EXISTS (
            SELECT 1 FROM bal_balon_ph_historial h
            WHERE h.id_balon = bal_balon.id AND h.estado = 1
              AND COALESCE(h.observacion, '') NOT ILIKE 'PH calculado desde fabricación%'
        )
    INTO
        v_anio_fabricacion,
        v_mes_fabricacion,
        v_fecha_fabricacion,
        v_fecha_ultima_ph,
        v_vigencia_ph,
        v_id_tipo_balon,
        v_tiene_historial_ph
    FROM bal_balon
    WHERE id = p_id AND estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('registro', NULL);
    END IF;

    -- Cambio manual de estado (ficha del cilindro). Los procesos automáticos
    -- (recojo, recarga, préstamo…) llaman con p_cambio_manual = FALSE y no se validan aquí.
    SELECT id_estado_balon INTO v_id_estado_anterior
    FROM bal_balon WHERE id = p_id AND estado = 1;

    v_cambia_estado := p_id_estado_balon IS NOT NULL
        AND p_id_estado_balon IS DISTINCT FROM v_id_estado_anterior;

    IF p_cambio_manual AND v_cambia_estado THEN
        SELECT UPPER(TRIM(glo.nombre)) INTO v_estado_nuevo_nombre
        FROM gen_lista_opciones glo
        WHERE glo.id = p_id_estado_balon AND glo.estado = 1;

        IF v_estado_nuevo_nombre IS NULL THEN
            RETURN json_build_object('error', 'El estado indicado no existe o está inactivo', 'registro', NULL);
        END IF;

        v_motivo := NULLIF(TRIM(p_motivo_cambio_estado), '');
        IF v_motivo IS NULL OR LENGTH(v_motivo) < 10 THEN
            RETURN json_build_object(
                'error', 'El cambio manual de estado requiere un comentario que justifique el motivo (mínimo 10 caracteres)',
                'registro', NULL
            );
        END IF;

        IF v_estado_nuevo_nombre IN ('PRESTADO_CLIENTE', 'EN_PODER_CLIENTE') THEN
            IF p_id_cliente_ubicacion IS NULL THEN
                RETURN json_build_object(
                    'error', 'Para pasar el cilindro a En préstamo o En poder de cliente debes seleccionar el cliente',
                    'registro', NULL
                );
            END IF;
            IF NOT EXISTS (
                SELECT 1 FROM cli_clientes WHERE id = p_id_cliente_ubicacion AND estado = 1
            ) THEN
                RETURN json_build_object('error', 'El cliente indicado no existe o está inactivo', 'registro', NULL);
            END IF;
        END IF;

        -- Se deja constancia de los procesos que seguían abiertos al forzar el estado.
        v_pendientes := bal_procesos_pendientes_balon(p_id) -> 'registros';
        SELECT string_agg(
                   (x ->> 'descripcion') || COALESCE(' (' || (x ->> 'estado_proceso') || ')', ''),
                   '; '
               )
        INTO v_resumen_pendientes
        FROM json_array_elements(COALESCE(v_pendientes, '[]'::JSON)) x;
    END IF;

    SELECT COALESCE(p_id_propietario, b.id_propietario)
    INTO v_id_propietario
    FROM bal_balon b
    WHERE b.id = p_id AND b.estado = 1;

    SELECT UPPER(glo.nombre) INTO v_prop_nombre
    FROM gen_lista_opciones glo
    WHERE glo.id = v_id_propietario;

    SELECT UPPER(glo.nombre) INTO v_prop_nombre_anterior
    FROM bal_balon b
    LEFT JOIN gen_lista_opciones glo ON glo.id = b.id_propietario
    WHERE b.id = p_id AND b.estado = 1;

    -- Liberación del propietario (ficha del cilindro): el envase era de un cliente,
    -- pasa a otro propietario y queda en un almacén nuestro. Ese cliente ya no lo
    -- tiene, así que también se borra la ubicación en cliente. Solo cuando el
    -- propietario se envía explícitamente (los procesos automáticos no lo envían).
    IF p_id_propietario IS NOT NULL
       AND COALESCE(v_prop_nombre_anterior, '') IN ('CLIENTE', 'GARANTIA_CLIENTE')
       AND COALESCE(v_prop_nombre, '') NOT IN ('CLIENTE', 'GARANTIA_CLIENTE')
       AND COALESCE(p_id_almacen, (SELECT id_almacen FROM bal_balon WHERE id = p_id)) IS NOT NULL
    THEN
        v_liberar_ubicacion := TRUE;
    END IF;

    IF v_prop_nombre = 'PLANTA' THEN
        SELECT COALESCE(p_id_planta, b.id_planta)
        INTO v_id_planta
        FROM bal_balon b
        WHERE b.id = p_id AND b.estado = 1;

        IF p_id_propietario IS NOT NULL AND p_id_planta IS NULL THEN
            SELECT CASE
                WHEN UPPER(COALESCE(prop.nombre, '')) = 'PLANTA' THEN b.id_planta
                ELSE NULL
            END
            INTO v_id_planta
            FROM bal_balon b
            LEFT JOIN gen_lista_opciones prop ON prop.id = b.id_propietario
            WHERE b.id = p_id AND b.estado = 1;
        END IF;

        IF v_id_planta IS NULL THEN
            RETURN json_build_object(
                'error', 'Si el propietario es planta, debe indicar el proveedor concreto (ej. Swiss Gas)',
                'registro', NULL
            );
        END IF;
        v_id_cliente_propietario := NULL;
    ELSIF v_prop_nombre IN ('CLIENTE', 'GARANTIA_CLIENTE') THEN
        SELECT COALESCE(p_id_cliente_propietario, b.id_cliente_propietario)
        INTO v_id_cliente_propietario
        FROM bal_balon b
        WHERE b.id = p_id AND b.estado = 1;

        IF p_id_propietario IS NOT NULL AND p_id_cliente_propietario IS NULL THEN
            SELECT CASE
                WHEN UPPER(COALESCE(prop.nombre, '')) IN ('CLIENTE', 'GARANTIA_CLIENTE')
                THEN b.id_cliente_propietario
                ELSE NULL
            END
            INTO v_id_cliente_propietario
            FROM bal_balon b
            LEFT JOIN gen_lista_opciones prop ON prop.id = b.id_propietario
            WHERE b.id = p_id AND b.estado = 1;
        END IF;

        IF v_id_cliente_propietario IS NULL THEN
            RETURN json_build_object(
                'error', 'Si el propietario es cliente, debe indicar el cliente propietario',
                'registro', NULL
            );
        END IF;
        v_id_planta := NULL;
    ELSE
        v_id_planta := NULL;
        v_id_cliente_propietario := NULL;
    END IF;

    IF v_id_tipo_balon IS NULL THEN
        RETURN json_build_object('error', 'El tipo de balón es obligatorio', 'registro', NULL);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM bal_tipo_balon WHERE id = v_id_tipo_balon AND estado = 1
    ) THEN
        RETURN json_build_object('error', 'El tipo de balón indicado no existe o está inactivo', 'registro', NULL);
    END IF;

    IF COALESCE(p_id_producto_gas, (
        SELECT id_producto_gas FROM bal_balon WHERE id = p_id
    )) IS NULL THEN
        RETURN json_build_object('error', 'El gas (producto) es obligatorio', 'registro', NULL);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pro_producto
        WHERE id = COALESCE(p_id_producto_gas, (
            SELECT id_producto_gas FROM bal_balon WHERE id = p_id
        ))
          AND estado = 1
          AND es_gas = TRUE
    ) THEN
        RETURN json_build_object(
            'error',
            'El gas indicado no existe, está inactivo o no es un producto de gas',
            'registro',
            NULL
        );
    END IF;

    IF v_anio_fabricacion IS NOT NULL AND v_mes_fabricacion IS NOT NULL THEN
        v_fecha_fabricacion := make_date(v_anio_fabricacion::INT, v_mes_fabricacion::INT, 1);
    ELSIF v_fecha_fabricacion IS NOT NULL THEN
        v_fecha_fabricacion := make_date(
            EXTRACT(YEAR FROM v_fecha_fabricacion)::INT,
            EXTRACT(MONTH FROM v_fecha_fabricacion)::INT,
            1
        );
        v_anio_fabricacion := COALESCE(v_anio_fabricacion, EXTRACT(YEAR FROM v_fecha_fabricacion)::SMALLINT);
        v_mes_fabricacion := COALESCE(v_mes_fabricacion, EXTRACT(MONTH FROM v_fecha_fabricacion)::SMALLINT);
    END IF;

    IF v_id_tipo_balon IS NOT NULL THEN
        SELECT COALESCE(p_vigencia_prueba_hidrostatica_anios, tb.vigencia_ph_anios, v_vigencia_ph, 5)
        INTO v_vigencia_ph
        FROM bal_tipo_balon tb
        WHERE tb.id = v_id_tipo_balon;
    END IF;

    IF p_fecha_ultima_prueba_hidrostatica IS NOT NULL THEN
        v_fecha_ultima_ph := make_date(
            EXTRACT(YEAR FROM p_fecha_ultima_prueba_hidrostatica)::INT,
            EXTRACT(MONTH FROM p_fecha_ultima_prueba_hidrostatica)::INT,
            1
        );
    ELSIF NOT v_tiene_historial_ph AND v_fecha_fabricacion IS NOT NULL THEN
        v_fecha_ultima_ph := v_fecha_fabricacion;
    ELSIF v_fecha_ultima_ph IS NOT NULL THEN
        v_fecha_ultima_ph := make_date(
            EXTRACT(YEAR FROM v_fecha_ultima_ph)::INT,
            EXTRACT(MONTH FROM v_fecha_ultima_ph)::INT,
            1
        );
    END IF;

    v_fecha_proxima_ph := COALESCE(
        CASE
            WHEN p_fecha_proxima_prueba_hidrostatica IS NOT NULL
            THEN make_date(
                EXTRACT(YEAR FROM p_fecha_proxima_prueba_hidrostatica)::INT,
                EXTRACT(MONTH FROM p_fecha_proxima_prueba_hidrostatica)::INT,
                1
            )
        END,
        CASE
            WHEN v_fecha_ultima_ph IS NOT NULL
            THEN (v_fecha_ultima_ph + make_interval(years => v_vigencia_ph))::DATE
        END
    );

    v_numero_serie := COALESCE(NULLIF(TRIM(p_numero_serie), ''), v_codigo);

    UPDATE bal_balon
    SET
        codigo_balon = COALESCE(v_codigo, codigo_balon),
        numero_serie = COALESCE(v_numero_serie, numero_serie),
        libro_cilindro = COALESCE(p_libro_cilindro, libro_cilindro),
        pagina_libro = COALESCE(p_pagina_libro, pagina_libro),
        fecha_registro = COALESCE(p_fecha_registro, fecha_registro),
        id_almacen = COALESCE(p_id_almacen, id_almacen),
        id_cliente_ubicacion = CASE
            WHEN v_liberar_ubicacion THEN NULL
            -- Pasarlo a mano a DISPONIBLE = llegó a nuestro almacén: ya no está en poder de
            -- ningún cliente. El propietario (empresa, cliente o planta) no cambia.
            WHEN p_cambio_manual AND v_cambia_estado AND v_estado_nuevo_nombre = 'DISPONIBLE' THEN NULL
            ELSE COALESCE(p_id_cliente_ubicacion, id_cliente_ubicacion)
        END,
        id_propietario = COALESCE(p_id_propietario, id_propietario),
        id_cliente_propietario = v_id_cliente_propietario,
        id_referencia = COALESCE(p_id_referencia, id_referencia),
        id_marca_cilindro = COALESCE(p_id_marca_cilindro, id_marca_cilindro),
        id_organo_inspector = COALESCE(p_id_organo_inspector, id_organo_inspector),
        organo_inspector_no_aplica = COALESCE(p_organo_inspector_no_aplica, organo_inspector_no_aplica),
        id_tipo_balon = COALESCE(p_id_tipo_balon, id_tipo_balon),
        id_producto_gas = COALESCE(p_id_producto_gas, id_producto_gas),
        id_estado_balon = COALESCE(p_id_estado_balon, id_estado_balon),
        id_planta = v_id_planta,
        fecha_ultima_prueba_hidrostatica = COALESCE(v_fecha_ultima_ph, fecha_ultima_prueba_hidrostatica),
        vigencia_prueba_hidrostatica_anios = COALESCE(v_vigencia_ph, vigencia_prueba_hidrostatica_anios),
        fecha_proxima_prueba_hidrostatica = COALESCE(v_fecha_proxima_ph, fecha_proxima_prueba_hidrostatica),
        fecha_fabricacion = COALESCE(v_fecha_fabricacion, fecha_fabricacion),
        anio_fabricacion = COALESCE(v_anio_fabricacion, anio_fabricacion),
        mes_fabricacion = COALESCE(v_mes_fabricacion, mes_fabricacion),
        numero_recepcion = COALESCE(p_numero_recepcion, numero_recepcion),
        presion_actual = COALESCE(p_presion_actual, presion_actual),
        observacion = COALESCE(p_observacion, observacion),
        tipo_valvula = CASE
            WHEN p_tipo_valvula IS NULL THEN tipo_valvula
            ELSE NULLIF(TRIM(p_tipo_valvula), '')
        END,
        peso_aproximado_kg = COALESCE(p_peso_aproximado_kg, peso_aproximado_kg),
        sello_inspeccion = CASE
            WHEN p_sello_inspeccion IS NULL THEN sello_inspeccion
            ELSE NULLIF(TRIM(p_sello_inspeccion), '')
        END,
        id_usuario_modificacion = p_id_usuario_auditoria,
        fecha_modificacion = NOW()
    WHERE id = p_id AND estado = 1;

    IF NOT FOUND THEN
        RETURN json_build_object('registro', NULL);
    END IF;

    IF p_cambio_manual AND v_cambia_estado THEN
        PERFORM bal_registrar_estado_historial(
            p_id_balon           => p_id,
            p_tipo_evento        => 'CAMBIO_MANUAL',
            p_id_estado_anterior => v_id_estado_anterior,
            p_id_estado_nuevo    => p_id_estado_balon,
            p_observacion        => LEFT(
                v_motivo || COALESCE(' | Procesos pendientes al cambiar: ' || v_resumen_pendientes, ''),
                500
            ),
            p_id_usuario         => p_id_usuario_auditoria
        );
    END IF;

    RETURN bal_obtener_balon(p_id);
END;
$function$;
