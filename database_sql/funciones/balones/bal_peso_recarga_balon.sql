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
