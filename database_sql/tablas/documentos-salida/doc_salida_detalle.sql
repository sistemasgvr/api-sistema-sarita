-- Líneas de un documento de salida con producto, balón y cantidad
CREATE TABLE public.doc_salida_detalle (
  id integer NOT NULL,
  id_doc_salida integer NOT NULL,
  item integer NOT NULL,
  id_producto integer,
  id_balon integer,
  descripcion character varying(300),
  id_unidad_medida integer,
  cantidad numeric(12, 4) DEFAULT 0 NOT NULL,
  glosa character varying(300),
  id_movimiento integer,
  estado integer DEFAULT 1 NOT NULL,
  id_usuario_creacion integer,
  id_usuario_modificacion integer,
  fecha_creacion timestamp without time zone DEFAULT now() NOT NULL,
  fecha_modificacion timestamp without time zone,
  -- Recarga en planta externa, por cilindro: comprobante de compra que lo cubre y datos de su
  -- ingreso. Que llegó lo prueba el movimiento de inventario, no la fecha.
  id_comprobante_compra integer,
  fecha_llegada date,
  id_almacen_llegada integer,
  serie_guia_ingreso character varying(10),
  numero_guia_ingreso character varying(15),
  -- Gas con que llegó un cilindro sin comprobante, en la unidad de su capacidad. Ya entró al stock: la
  -- compra que lo cubra después solo se asocia. NULL = su gas lo determina la compra o la guía.
  cantidad_gas_llegada numeric(12, 4),
  -- Compra con la que se registró su ingreso: al anularla, el cilindro vuelve a la planta y su gas sale.
  -- NULL = ingresó desde la guía.
  id_compra_ingreso integer,
  CONSTRAINT chk_doc_salida_detalle_item CHECK (
    (
      (id_producto IS NOT NULL)
      OR (id_balon IS NOT NULL)
    )
  )
);

CREATE SEQUENCE public.doc_salida_detalle_id_seq AS integer START
WITH
  1 INCREMENT BY 1 NO MINVALUE NO MAXVALUE CACHE 1;

ALTER SEQUENCE public.doc_salida_detalle_id_seq OWNED BY public.doc_salida_detalle.id;

ALTER TABLE ONLY public.doc_salida_detalle
ALTER COLUMN id
SET DEFAULT nextval('public.doc_salida_detalle_id_seq'::regclass);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_pkey PRIMARY KEY (id);

CREATE INDEX idx_doc_salida_detalle_balon ON public.doc_salida_detalle USING btree (id_balon);

CREATE INDEX idx_doc_salida_detalle_doc ON public.doc_salida_detalle USING btree (id_doc_salida);

CREATE INDEX idx_doc_salida_detalle_compra ON public.doc_salida_detalle USING btree (id_comprobante_compra)
WHERE
  (id_comprobante_compra IS NOT NULL);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_comprobante_compra_fkey FOREIGN KEY (id_comprobante_compra) REFERENCES public.com_comprobante_compra (id);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_compra_ingreso_fkey FOREIGN KEY (id_compra_ingreso) REFERENCES public.com_comprobante_compra (id);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_almacen_llegada_fkey FOREIGN KEY (id_almacen_llegada) REFERENCES public.gen_almacen (id);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_balon_fkey FOREIGN KEY (id_balon) REFERENCES public.bal_balon (id);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_doc_salida_fkey FOREIGN KEY (id_doc_salida) REFERENCES public.doc_salida (id);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_movimiento_fkey FOREIGN KEY (id_movimiento) REFERENCES public.inv_movimiento (id);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_producto_fkey FOREIGN KEY (id_producto) REFERENCES public.pro_producto (id);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_unidad_medida_fkey FOREIGN KEY (id_unidad_medida) REFERENCES public.gen_lista_opciones (id);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_usuario_creacion_fkey FOREIGN KEY (id_usuario_creacion) REFERENCES public.auth_usuarios (id);

ALTER TABLE ONLY public.doc_salida_detalle
ADD CONSTRAINT doc_salida_detalle_id_usuario_modificacion_fkey FOREIGN KEY (id_usuario_modificacion) REFERENCES public.auth_usuarios (id);
