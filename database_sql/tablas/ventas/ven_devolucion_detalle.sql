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
