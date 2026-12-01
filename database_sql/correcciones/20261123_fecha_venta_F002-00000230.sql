-- F002-00000230 (id 536): la venta fue el 21/11/2026 y se guardó sin fecha de venta (contaba el 23).
-- Solo cambia fecha_venta; la emisión (23/11), el XML y el estado SUNAT no se tocan.
-- Pago único por Yape; la caja del 21 (sesión 42) está ABIERTA y suma en vivo: no hay arqueo que recalcular.
BEGIN;
SET LOCAL TIME ZONE 'America/Lima';

DO $$
DECLARE
    v_filas INTEGER;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM public.fin_caja_sesion s
        JOIN public.gen_lista_opciones o ON o.id = s.id_estado
        WHERE s.fecha = DATE '2026-11-21' AND s.id_sucursal = 1 AND s.estado = 1
          AND UPPER(o.nombre) = 'ABIERTA'
    ) THEN
        RAISE EXCEPTION 'La caja del 21/11/2026 ya no está abierta: no se corrige';
    END IF;

    UPDATE public.ven_comprobante
    SET fecha_venta = DATE '2026-11-21',
        fecha_modificacion = NOW()
    WHERE id = 536
      AND serie = 'F002' AND numero = '00000230'
      AND fecha = DATE '2026-11-23'
      AND fecha_venta IS NULL
      AND estado = 1;

    GET DIAGNOSTICS v_filas = ROW_COUNT;
    IF v_filas <> 1 THEN
        RAISE EXCEPTION 'Se esperaba 1 fila y se afectaron %', v_filas;
    END IF;
END $$;

COMMIT;
