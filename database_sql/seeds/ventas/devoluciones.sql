-- Catálogos y permisos del módulo de devoluciones (idempotente)
INSERT INTO gen_lista (id, nombre, descripcion, estado)
SELECT (SELECT COALESCE(MAX(id), 0) + 1 FROM gen_lista), 'MotivoDevolucion', 'Motivo de una devolución de cliente', 1
WHERE NOT EXISTS (SELECT 1 FROM gen_lista WHERE nombre = 'MotivoDevolucion');

SELECT setval('public.gen_lista_id_seq', GREATEST((SELECT MAX(id) FROM gen_lista), 1));

INSERT INTO gen_lista_opciones (id_lista, nombre, descripcion, estado)
SELECT l.id, v.nombre, v.descripcion, 1
FROM gen_lista l
CROSS JOIN (
  VALUES
    ('PRODUCTO_DEFECTUOSO', 'Producto defectuoso'),
    ('ERROR_DE_DESPACHO', 'Error de despacho'),
    ('CLIENTE_DESISTE', 'El cliente desiste de la compra'),
    ('OTRO', 'Otro motivo')
) AS v (nombre, descripcion)
WHERE l.nombre = 'MotivoDevolucion'
  AND NOT EXISTS (
    SELECT 1 FROM gen_lista_opciones o WHERE o.id_lista = l.id AND o.nombre = v.nombre
  );

INSERT INTO gen_lista_opciones (id_lista, nombre, descripcion, estado)
SELECT l.id, v.nombre, v.descripcion, 1
FROM gen_lista l
CROSS JOIN (
  VALUES
    ('TipoDocumentoRef', 'DEVOLUCION_VENTA', 'Devolución de venta (cliente)'),
    ('CategoriaGasto', 'DEVOLUCION_CLIENTE', 'Reembolso en efectivo por devolución de cliente'),
    ('MedioPago', 'AJUSTE_DEVOLUCION', 'Cancelación de cuenta por cobrar por devolución')
) AS v (lista, nombre, descripcion)
WHERE l.nombre = v.lista
  AND NOT EXISTS (
    SELECT 1 FROM gen_lista_opciones o WHERE o.id_lista = l.id AND o.nombre = v.nombre
  );

-- Medio interno (como AJUSTE_NC): cancela la cuenta por cobrar sin mover caja.
INSERT INTO fin_medio_pago_config (
  id_medio_pago, es_efectivo, afecta_caja, requiere_cuenta_bancaria,
  requiere_numero_operacion, es_credito, orden, estado
)
SELECT o.id, FALSE, FALSE, FALSE, FALSE, FALSE, 910, 1
FROM gen_lista l
JOIN gen_lista_opciones o ON o.id_lista = l.id AND o.nombre = 'AJUSTE_DEVOLUCION'
WHERE l.nombre = 'MedioPago'
ON CONFLICT (id_medio_pago) DO UPDATE
SET
  es_efectivo = FALSE,
  afecta_caja = FALSE,
  es_credito = FALSE,
  fecha_modificacion = NOW();

INSERT INTO auth_permisos (nombre, descripcion, estado)
SELECT v.nombre, v.descripcion, TRUE
FROM (
  VALUES
    ('devoluciones.listar', 'Listar devoluciones de clientes'),
    ('devoluciones.ver', 'Ver detalle de una devolución'),
    ('devoluciones.crear', 'Registrar devoluciones de clientes'),
    ('devoluciones.anular', 'Anular devoluciones de clientes')
) AS v (nombre, descripcion)
WHERE NOT EXISTS (SELECT 1 FROM auth_permisos p WHERE p.nombre = v.nombre);
