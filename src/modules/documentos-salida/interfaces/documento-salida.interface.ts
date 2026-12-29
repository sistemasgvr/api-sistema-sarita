/** Fila del detalle tal como lo arma `doc_obtener_salida`. Cuando el documento
 * viene de una venta el detalle es la unión de dos orígenes: `VENTA` son los
 * ítems de `ven_comprobante_detalle` y `PRESTAMO` los cilindros entregados en
 * préstamo por esa misma venta (`bal_prestamo_detalle`, rol ENTREGADO), que van
 * como fila propia porque físicamente también se los lleva el cliente. Sin
 * venta el detalle es el propio `doc_salida_detalle` (`PROPIO`). */
export interface DocumentoSalidaDetalleRegistro {
  id: number;
  item: number;
  id_producto: number | null;
  codigo_producto: string | null;
  descripcion: string | null;
  id_balon: number | null;
  codigo_balon: string | null;
  id_tipo_balon?: number | null;
  nombre_tipo_balon?: string | null;
  nombre_almacen_balon?: string | null;
  /**
   * Capacidad del tipo de cilindro y su unidad. En planta externa el editor las
   * suma por gas para topar cuánta cantidad se puede declarar que sale.
   */
  capacidad_balon?: number | null;
  unidad_capacidad_balon?: string | null;
  /** Gas del cilindro: una ficha de lote y protocolo cubre un solo gas. */
  id_producto_gas_balon?: number | null;
  nombre_producto_gas_balon?: string | null;
  codigo_producto_gas_balon?: string | null;
  numero_serie_balon?: string | null;
  id_lote_protocolo_vigente?: number | null;
  cantidad: number;
  id_unidad_medida: number | null;
  nombre_unidad_medida: string | null;
  codigo_unidad_medida: string | null;
  nombre_producto: string | null;
  glosa: string | null;
  id_movimiento: number | null;
  origen_detalle: 'VENTA' | 'PRESTAMO' | 'PROPIO';
  /** Recarga en planta externa: situación de cada cilindro. NULL en lo demás. */
  llego?: boolean | null;
  fecha_llegada?: string | null;
  id_almacen_llegada?: number | null;
  nombre_almacen_llegada?: string | null;
  serie_guia_ingreso?: string | null;
  numero_guia_ingreso?: string | null;
  /** Gas con que llegó sin comprobante (unidad de su capacidad). */
  cantidad_gas_llegada?: number | null;
  id_comprobante_compra?: number | null;
  comprobante_compra?: string | null;
}

/** Compra vigente vinculada a una recarga en planta externa. */
export interface DocumentoSalidaCompraRegistro {
  id: number;
  serie: string | null;
  numero: string | null;
  fecha: string;
  total_importe: number;
  total_cilindros: number;
}

export interface DocumentoSalidaReferenciaRegistro {
  id: number;
  id_tipo_comprobante: number | null;
  nombre_tipo_comprobante: string | null;
  codigo_tipo_comprobante: string | null;
  id_comprobante: number | null;
  serie: string | null;
  numero: string | null;
  fecha: string | null;
}

/** Cabecera completa devuelta por `doc_obtener_salida`. */
export interface DocumentoSalidaRegistro {
  id_actividad_reparto?: number | null;
  /** Reparto sin terminar: una guía de recarga no admite compras ni ingresos mientras lo tenga. */
  id_reparto_activo?: number | null;
  estado_reparto_activo?: string | null;
  id_empresa: number | null;
  id: number;
  numero: string;
  id_tipo_orden: number;
  nombre_tipo_orden: string;
  id_estado_ciclo: number;
  nombre_estado_ciclo: 'BORRADOR' | 'GENERADA' | 'EMITIDA_SUNAT' | 'ANULADA';
  emitido_sunat: boolean;
  id_venta: number | null;
  serie_venta: string | null;
  numero_venta: string | null;
  id_doc_salida_origen: number | null;
  id_sucursal: number;
  nombre_sucursal: string | null;
  id_almacen: number;
  nombre_almacen: string | null;
  direccion_almacen?: string | null;
  /** Destino del traslado: mueve el stock y da el punto de llegada de la GRE. */
  id_almacen_destino?: number | null;
  nombre_almacen_destino?: string | null;
  direccion_almacen_destino?: string | null;
  id_distrito_almacen_destino?: number | null;
  id_provincia_almacen_destino?: number | null;
  id_departamento_almacen_destino?: number | null;
  id_pais_almacen_destino?: number | null;
  /** Almacén al que llegaron los cilindros de planta externa (no pisa el origen). */
  id_almacen_retorno?: number | null;
  nombre_almacen_retorno?: string | null;
  id_cliente: number | null;
  nombre_cliente: string | null;
  id_destinatario: number | null;
  destinatario_nombre: string | null;
  destinatario_documento: string | null;
  nombre_destinatario: string | null;
  documento_destinatario: string | null;
  nombre_tipo_doc_destinatario: string | null;
  documento_cliente: string | null;
  nombre_tipo_doc_cliente: string | null;
  id_proveedor: number | null;
  nombre_proveedor: string | null
  documento_proveedor?: string | null;
  fecha: string;
  fecha_emision_gre?: string | null;
  gre_estado_envio?: string | null;
  /** Entorno del PSE (beta/produccion) con el que se envió el último intento. */
  gre_entorno?: string | null;
  fecha_traslado: string | null;
  fecha_retorno: string | null;
  id_tipo_guia_remision: number | null;
  nombre_tipo_guia_remision: string | null;
  codigo_tipo_guia: string | null;
  serie: string | null;
  numero_sunat: string | null;
  id_estado_sunat: number | null;
  nombre_estado_sunat: string | null;
  ticket_sunat: string | null;
  hash_documento: string | null;
  cdr_respuesta: string | null;
  tipo_cambio: number | null;
  id_motivo_traslado: number | null;
  nombre_motivo_traslado: string | null;
  codigo_motivo_traslado: string | null;
  id_modalidad_traslado: number | null;
  nombre_modalidad_traslado: string | null;
  codigo_modalidad_traslado: string | null;
  id_unidad_medida: number | null;
  nombre_unidad_medida: string | null;
  codigo_unidad_medida: string | null;
  peso_bruto: number | null;
  numero_bultos: number | null;
  direccion_origen: string | null;
  id_distrito_origen: number | null;
  ubigeo_origen: string | null;
  id_provincia_origen: number | null;
  id_departamento_origen: number | null;
  id_pais_origen: number | null;
  direccion_llegada: string | null;
  id_distrito_llegada: number | null;
  ubigeo_llegada: string | null;
  id_provincia_llegada: number | null;
  id_departamento_llegada: number | null;
  id_pais_llegada: number | null;
  direccion_entrega: string | null;
  referencia_entrega: string | null;
  latitud: number | null;
  longitud: number | null;
  id_distrito_entrega: number | null;
  nombre_distrito_entrega: string | null;
  ubigeo_entrega: string | null;
  id_provincia_entrega: number | null;
  id_departamento_entrega: number | null;
  id_pais_entrega: number | null;
  id_direccion_cliente: number | null;
  id_transportista: number | null;
  nombre_transportista: string | null;
  documento_transportista: string | null;
  id_chofer: number | null;
  nombre_chofer: string | null;
  nombres_chofer?: string | null;
  apellido_paterno_chofer?: string | null;
  apellido_materno_chofer?: string | null;
  documento_chofer: string | null;
  codigo_tipo_doc_chofer: string | null;
  licencia_chofer: string | null;
  licencia_chofer_vencimiento?: string | null;
  id_vehiculo: number | null;
  placa_vehiculo: string | null;
  placa: string | null;
  id_responsable: number | null;
  remitente_nombre: string | null;
  remitente_documento: string | null;
  id_comprobante_compra: number | null;
  serie_guia_salida: string | null;
  numero_guia_salida: string | null;
  serie_guia_ingreso: string | null;
  numero_guia_ingreso: string | null;
  serie_factura: string | null;
  numero_factura: string | null;
  fecha_llegada_almacen: string | null;
  lote: string | null;
  fecha_vencimiento_lote: string | null;
  fecha_prueba_hidrostatica: string | null;
  id_lote_protocolo?: number | null;
  /**
   * Los envases ya entraron al almacén (ENTRADA_PLANTA_EXTERNA vigente). Es el
   * único signo de que la recarga volvió: `fecha_llegada_almacen` es un dato
   * del retorno, no su prueba.
   */
  retorno_fisico?: boolean;
  periodo_contable: string | null;
  operacion: string | null;
  observaciones: string | null;
  /** Texto público de la guía: viaja a SUNAT y se imprime. */
  glosa: string | null;
  id_archivo_pdf: number | null;
  estado: number;
  fecha_creacion: string;
  fecha_modificacion: string | null;
  id_usuario_creacion: number | null;
  nombre_usuario_creacion: string | null;
  detalle_desde_venta: boolean;
  venta_anulada: boolean;
  detalle: DocumentoSalidaDetalleRegistro[];
  /** Avance de la recarga en planta externa (NULL en otros documentos). */
  total_cilindros?: number | null;
  total_llegados?: number | null;
  total_con_comprobante?: number | null;
  compras?: DocumentoSalidaCompraRegistro[];
  referencias: DocumentoSalidaReferenciaRegistro[];
}

export interface DocumentoSalidaCompletoResult {
  registro: DocumentoSalidaRegistro | null;
  error?: string;
}

/** Fila liviana de `doc_listar_salidas`. */
export interface DocumentoSalidaListItem {
  id: number;
  numero: string;
  id_tipo_orden: number;
  nombre_tipo_orden: string;
  id_estado_ciclo: number;
  nombre_estado_ciclo: string;
  emitido_sunat: boolean;
  serie: string | null;
  numero_sunat: string | null;
  id_estado_sunat: number | null;
  nombre_estado_sunat: string | null;
  id_venta: number | null;
  serie_venta: string | null;
  numero_venta: string | null;
  fecha: string;
  fecha_emision_gre?: string | null;
  gre_estado_envio?: string | null;
  fecha_traslado: string | null;
  fecha_llegada_almacen: string | null;
  id_sucursal: number;
  nombre_sucursal: string | null;
  id_almacen: number;
  nombre_almacen: string | null;
  direccion_almacen?: string | null;
  /** Destino del traslado: mueve el stock y da el punto de llegada de la GRE. */
  id_almacen_destino?: number | null;
  nombre_almacen_destino?: string | null;
  /** Almacén al que llegaron los cilindros de planta externa (no pisa el origen). */
  id_almacen_retorno?: number | null;
  nombre_almacen_retorno?: string | null;
  /** Los envases ya entraron al almacén: la recarga volvió de verdad. */
  retorno_fisico?: boolean;
  id_cliente: number | null;
  nombre_cliente: string | null;
  id_proveedor: number | null;
  nombre_proveedor: string | null
  documento_proveedor?: string | null;
  id_comprobante_compra: number | null;
  lote: string | null;
  observaciones: string | null;
  detalle_desde_venta: boolean;
  total_items: number;
  total_cilindros?: number;
  /** Solo recarga en planta externa. */
  total_llegados?: number | null;
  total_con_comprobante?: number | null;
  fecha_creacion: string;
}

export interface DocumentoSalidaListResumen {
  total: number;
  borrador: number;
  generada: number;
  emitida_sunat: number;
  anulada: number;
  [key: string]: unknown;
}

export interface DocumentoSalidaListResult {
  registros: DocumentoSalidaListItem[];
  total: number;
  resumen: DocumentoSalidaListResumen;
}

/** Serie de guía de remisión con su correlativo (doc_listar_series_gre). */
export interface SerieGre {
  serie: string;
  ultimo_numero: string | null;
  siguiente_numero: string;
  total: number;
}

export interface DocSalidaEliminarDetalleResult {
  eliminado: boolean;
  id: number;
  error?: string;
}

/** Empresa emisora con su domicilio fiscal (gen_empresa + ubigeo). */
export interface EmpresaEmisora {
  id: number;
  ruc: string;
  razon_social: string | null;
  nombre_comercial: string | null;
  direccion: string | null;
  id_distrito?: number | null;
  codigo_ubigeo?: string | null;
  nombre_distrito?: string | null;
  nombre_provincia?: string | null;
  nombre_departamento?: string | null;
}

export type GreSeveridad = 'error' | 'advertencia';

/** Problema detectado por la prevalidación GRE; `campo` apunta al dato a corregir. */
export interface GreProblema {
  codigo: string;
  campo: string;
  mensaje: string;
  severidad: GreSeveridad;
}

export interface GreIntentoRegistro {
  id: number;
  estado: string;
  entorno: string | null;
  id_actividad_reparto?: number | null;
  id_empresa: number | null;
  ruc_emisor: string | null;
  ticket: string | null;
  consultas: number;
  proxima_consulta: string | null;
  creado: string;
  actualizado: string;
  respuesta: unknown;
  consultas_detalle: { id: number; creado: string; respuesta: unknown }[];
}
