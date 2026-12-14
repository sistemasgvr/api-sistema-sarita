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
