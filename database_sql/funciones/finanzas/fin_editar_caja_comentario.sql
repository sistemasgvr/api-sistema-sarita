-- Edita el comentario de apertura, cierre o reapertura de una caja (abierta o cerrada) y conserva el texto original
DROP FUNCTION IF EXISTS public.fin_editar_caja_comentario (
  p_id_sesion integer,
  p_id_evento integer,
  p_observacion character varying,
  p_id_usuario integer
);

CREATE OR REPLACE FUNCTION public.fin_editar_caja_comentario (
  p_id_sesion integer,
  p_id_evento integer,
  p_observacion character varying,
  p_id_usuario integer DEFAULT NULL::integer
) RETURNS json LANGUAGE plpgsql AS $function$
DECLARE
    v_evento RECORD;
    v_texto VARCHAR;
    v_registro JSON;
BEGIN
    SET TIME ZONE 'America/Lima';

    v_texto := NULLIF(TRIM(p_observacion), '');

    IF v_texto IS NULL THEN
        RETURN json_build_object('error', 'El comentario no puede quedar vacío', 'registro', NULL);
    END IF;

    IF LENGTH(v_texto) > 500 THEN
        RETURN json_build_object('error', 'El comentario no puede superar los 500 caracteres', 'registro', NULL);
    END IF;

    -- Bloquea la sesión para no cruzarse con un cierre o una reapertura simultánea.
    PERFORM 1
    FROM fin_caja_sesion s
    WHERE s.id = p_id_sesion AND s.estado = 1
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN json_build_object('error', 'Sesión de caja no encontrada', 'registro', NULL);
    END IF;

    SELECT e.* INTO v_evento
    FROM fin_caja_sesion_evento e
    WHERE e.id = p_id_evento AND e.id_sesion = p_id_sesion;

    IF NOT FOUND THEN
        RETURN json_build_object('error', 'Comentario no encontrado', 'registro', NULL);
    END IF;

    IF v_evento.tipo NOT IN ('ABRIR', 'CERRAR', 'REABRIR') THEN
        RETURN json_build_object('error', 'Este comentario lo genera el sistema y no se puede editar', 'registro', NULL);
    END IF;

    IF v_texto = TRIM(COALESCE(v_evento.observacion, '')) THEN
        RETURN json_build_object('error', 'El comentario no cambió', 'registro', NULL);
    END IF;

    -- El original es el texto previo a la primera edición ('' si no tenía comentario).
    UPDATE fin_caja_sesion_evento
    SET observacion = v_texto,
        observacion_original = CASE
            WHEN fecha_edicion IS NULL THEN COALESCE(observacion, '')
            ELSE observacion_original
        END,
        id_usuario_edicion = p_id_usuario,
        fecha_edicion = NOW()
    WHERE id = p_id_evento;

    -- La sesión guarda copia del último comentario de apertura y de cierre (historial y su Excel).
    IF v_evento.tipo = 'CERRAR' THEN
        UPDATE fin_caja_sesion s
        SET observacion_cierre = v_texto,
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE s.id = p_id_sesion
          AND s.fecha_cierre IS NOT NULL
          AND NOT EXISTS (
              SELECT 1 FROM fin_caja_sesion_evento x
              WHERE x.id_sesion = p_id_sesion AND x.tipo = 'CERRAR' AND x.id > p_id_evento
          );
    ELSE
        UPDATE fin_caja_sesion s
        SET observacion_apertura = v_texto,
            id_usuario_modificacion = p_id_usuario,
            fecha_modificacion = NOW()
        WHERE s.id = p_id_sesion
          AND NOT EXISTS (
              SELECT 1 FROM fin_caja_sesion_evento x
              WHERE x.id_sesion = p_id_sesion AND x.tipo IN ('ABRIR', 'REABRIR') AND x.id > p_id_evento
          );
    END IF;

    SELECT row_to_json(t) INTO v_registro
    FROM (
        SELECT
            e.id,
            e.id_sesion AS "idSesion",
            e.tipo,
            e.observacion,
            e.observacion_original AS "observacionOriginal",
            ue.nombre AS "usuarioEdicion",
            e.fecha_edicion AS "fechaEdicion"
        FROM fin_caja_sesion_evento e
        LEFT JOIN auth_usuarios ue ON ue.id = e.id_usuario_edicion
        WHERE e.id = p_id_evento
    ) t;

    RETURN json_build_object('registro', v_registro);
END;
$function$;
