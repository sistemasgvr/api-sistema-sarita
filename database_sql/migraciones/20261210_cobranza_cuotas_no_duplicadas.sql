-- Pagos de cuotas distintas del mismo plan comparten comprobante y tercero.
-- Evita que la validación de duplicados bloquee una cuota pagada legítimamente.
-- Los pagos repetidos en la misma cuota siguen marcándose como duplicados.
BEGIN;

DO $mig$
DECLARE
    v_ancla CONSTANT text := 'WHERE p.estado = 1';
    v_restriccion CONSTANT text := 'WHERE p.estado = 1' || E'\n      AND (v_cuenta.id_cuenta_padre IS NULL OR c.id_cuenta_padre IS DISTINCT FROM v_cuenta.id_cuenta_padre OR c.id = v_cuenta.id)';
    v_def text;
    v_ocurrencias integer;
BEGIN
    SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p
    WHERE p.proname = 'fin_verificar_duplicado_pago'
      AND p.pronamespace = 'public'::regnamespace
      AND p.pronargs = 5;

    IF v_def IS NULL THEN
        RAISE EXCEPTION 'No existe fin_verificar_duplicado_pago con 5 parámetros';
    END IF;

    IF position('v_cuenta.id_cuenta_padre IS NULL' IN v_def) > 0 THEN
        RETURN;
    END IF;

    v_ocurrencias := (length(v_def) - length(replace(v_def, v_ancla, ''))) / length(v_ancla);
    IF v_ocurrencias <> 3 THEN
        RAISE EXCEPTION 'fin_verificar_duplicado_pago tiene otro cuerpo: aplicar funciones/finanzas/fin_verificar_duplicado_pago.sql';
    END IF;

    v_def := replace(v_def, v_ancla, v_restriccion);
    EXECUTE v_def;
END;
$mig$;

COMMIT;
