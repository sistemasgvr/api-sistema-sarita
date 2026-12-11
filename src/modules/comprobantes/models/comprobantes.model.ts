import { adjuntarTributos } from '../../../common/helpers/tributos-vinculados.helper';
import { randomUUID } from 'node:crypto';
import { Injectable } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import {
  AuthDeleteResult,
  AuthListResult,
  AuthSingleResult,
} from '../../../common/interfaces/auth-db.interface';
import { DatabaseService } from '../../../database/database.service';
import type {
  ComprobanteCompletoResult,
  ComprobanteRegistro,
  ComprobanteResumenDiarioItem,
  ResumenDiarioCompletoResult,
  SiguienteCorrelativoResumenResult,
} from '../interfaces/comprobante.interface';
import {
  ComprobanteCuotaDto,
  CambioBalonVsdDto,
  ComprobanteDetalleDto,
  ConvertirTipoComprobanteDto,
  CreateComprobantesDto,
  EfectosPosDto,
  FiltroComprobantesDto,
  FiltroResumenDiarioDto,
  RegistrarCobroComprobanteDto,
  RegistrarRespuestaSunatDto,
  SiguienteNumeroQueryDto,
  UpdateComprobantesDto,
} from '../dto/comprobantes.dto';

export interface SiguienteNumeroResult {
  serie: string;
  id_tipo_comprobante: number;
  ultimo_numero: string | null;
  numero: string;
  error?: string;
}

function mapDetallesToJson(detalles: ComprobanteDetalleDto[]) {
  return JSON.stringify(
    detalles.map((d) => ({
      id_producto: d.idProducto,
      cantidad: d.cantidad,
      precio_unitario: d.precioUnitario,
      descuento: d.descuento ?? 0,
      porcentaje_igv: d.porcentajeIgv ?? 18,
      id_afectacion_igv: d.idAfectacionIgv ?? null,
      descripcion: d.descripcion ?? null,
      id_unidad_medida: d.idUnidadMedida ?? null,
      item: d.item ?? null,
      id_balon: d.idBalon ?? null,
      capacidad_cilindro: d.capacidadCilindro ?? null,
      id_estado_cilindro: d.idEstadoCilindro ?? null,
      no_mueve_kardex: d.noMueveKardex ?? false,
    })),
  );
}

function mapEfectosPosToJson(efectos?: EfectosPosDto | null) {
  if (!efectos) return null;
  const hasAny =
    (efectos.recargas?.length ?? 0) > 0 ||
    (efectos.prestamos?.length ?? 0) > 0 ||
    (efectos.alquileres?.length ?? 0) > 0 ||
    (efectos.mantenimientos?.length ?? 0) > 0 ||
    (efectos.bajas?.length ?? 0) > 0;
  if (!hasAny) return null;
  return JSON.stringify(efectos);
}

function mapCuotasToJson(cuotas?: ComprobanteCuotaDto[]) {
  if (!cuotas?.length) return null;

  return JSON.stringify(
    cuotas.map((c) => ({
      numero_cuota: c.numeroCuota,
      fecha_vencimiento: c.fechaVencimiento,
      monto: c.monto,
      monto_pagado: c.montoPagado ?? 0,
      id_estado: c.idEstado ?? null,
    })),
  );
}

interface EmpresaEmisoraRow {
  codigo_ubigeo: string | null;
  nombre_distrito: string | null;
  nombre_provincia: string | null;
  nombre_departamento: string | null;
  id: number;
  ruc: string;
  razon_social: string | null;
  nombre_comercial: string | null;
  direccion: string | null;
}

@Injectable()
export class ComprobantesModel {
  async reclamarOperacionCpe(idEmpresa: number): Promise<string | null> {
    const token=randomUUID();
    const {rows}=await this.db.query<{token:string}>(
      `INSERT INTO ven_cpe_operacion_control(id_empresa,token,vencimiento) VALUES($1,$2,NOW()+INTERVAL '10 minutes')
       ON CONFLICT(id_empresa) DO UPDATE SET token=EXCLUDED.token,vencimiento=EXCLUDED.vencimiento
       WHERE ven_cpe_operacion_control.vencimiento <= NOW() RETURNING token`,[idEmpresa,token]);
    return rows[0]?.token ?? null;
  }
  async liberarOperacionCpe(idEmpresa: number, token: string) {
    await this.db.query('UPDATE ven_cpe_operacion_control SET vencimiento=NOW() WHERE id_empresa=$1 AND token=$2',[idEmpresa,token]);
  }
  async pendientesDeVerificacion() {
    const { rows } = await this.db.query<{ id: number }>(
      `SELECT c.id FROM ven_comprobante c
       JOIN gen_lista_opciones t ON t.id=c.id_tipo_comprobante
       JOIN gen_lista_opciones s ON s.id=c.id_estado_sunat
       WHERE c.estado=1 AND t.descripcion IN ('01','03') AND s.nombre='PENDIENTE'
         AND c.cdr_respuesta LIKE '%emision_por_confirmar%'
         AND (c.cpe_verificacion IS NULL OR (c.cpe_verificacion->>'verificadoEn')::timestamptz < NOW()-INTERVAL '60 seconds')
       ORDER BY c.cpe_verificacion->>'verificadoEn' NULLS FIRST, c.id LIMIT 3`,
    );
    return rows;
  }

  async reclamarVerificacionGlobal(): Promise<string | null> {
    const token = randomUUID();
    const { rows } = await this.db.query<{ token: string }>(
      `INSERT INTO ven_cpe_verificacion_control(id,token,vencimiento) VALUES(1,$1,NOW()+INTERVAL '10 minutes')
       ON CONFLICT(id) DO UPDATE SET token=EXCLUDED.token,vencimiento=EXCLUDED.vencimiento
       WHERE ven_cpe_verificacion_control.vencimiento <= NOW() RETURNING token`, [token],
    );
    return rows[0]?.token ?? null;
  }

  async liberarVerificacionGlobal(token: string) {
    await this.db.query('UPDATE ven_cpe_verificacion_control SET vencimiento=NOW() WHERE id=1 AND token=$1',[token]);
  }

  async guardarVerificacion(id: number, doc: ComprobanteRegistro, evidencia: unknown, rechazo: string | null, usuario?: number) {
    const idRechazado = rechazo ? await this.resolverIdEstadoSunat('RECHAZADO') : null;
    const { rowCount } = await this.db.query(
      `UPDATE ven_comprobante c SET cpe_verificacion=$2::jsonb,
         id_estado_sunat=CASE WHEN $7::int IS NOT NULL AND s.nombre NOT IN ('ACEPTADO','BAJA') THEN $7 ELSE c.id_estado_sunat END,
         cdr_respuesta=CASE WHEN $7::int IS NOT NULL AND s.nombre NOT IN ('ACEPTADO','BAJA') THEN $8 ELSE c.cdr_respuesta END,
         id_usuario_modificacion=CASE WHEN $7::int IS NOT NULL AND s.nombre NOT IN ('ACEPTADO','BAJA') THEN $9 ELSE c.id_usuario_modificacion END,
         fecha_modificacion=CASE WHEN $7::int IS NOT NULL AND s.nombre NOT IN ('ACEPTADO','BAJA') THEN NOW() ELSE c.fecha_modificacion END
       FROM gen_lista_opciones s
       WHERE c.id=$1 AND c.estado=1 AND s.id=c.id_estado_sunat
         AND c.serie=$3 AND c.numero=$4 AND c.total_importe=$5
         AND (SELECT descripcion FROM gen_lista_opciones WHERE id=c.id_tipo_comprobante)=$10
         AND COALESCE(c.fecha_emision_cpe,c.fecha::date)=$6::date
         AND (c.cpe_verificacion IS NULL OR c.cpe_verificacion->>'verificadoEn' <= ($2::jsonb)->>'verificadoEn')`,
      [id,JSON.stringify(evidencia),doc.serie,doc.numero,Number(doc.total_importe),doc.fecha_emision_cpe??doc.fecha,idRechazado,rechazo,usuario??null,doc.codigo_tipo_comprobante],
    );
    return rowCount === 1;
  }

  async evidenciasCdr(ids: number[]) {
    if (!ids.length) return [];
    const { rows } = await this.db.query<{ id: number; cdr_respuesta: string | null; cpe_verificacion: Record<string, any> | null; fecha_emision_cpe: string | null; emision_en_curso: boolean; validez_aceptada: boolean; permite_edicion_segura: boolean; tiene_cambio_fisico: boolean }>(
      `SELECT c.id, c.cdr_respuesta, c.cpe_verificacion, c.fecha_emision_cpe::text, ven_cpe_validez_aceptada(c) AS validez_aceptada,
              ven_comprobante_permite_edicion(c) AS permite_edicion_segura,
              EXISTS(SELECT 1 FROM ven_vsd_operacion o WHERE o.id_comprobante=c.id AND o.tipo='CAMBIO_BALON' AND o.datos->>'tipoOperacion'='CAMBIO') AS tiene_cambio_fisico,
              EXISTS (SELECT 1 FROM pg_locks l
                      WHERE l.locktype='advisory' AND l.granted
                        AND l.classid=872016 AND l.objid=c.id::oid AND l.objsubid=2
                        AND l.database=(SELECT oid FROM pg_database WHERE datname=current_database()))
                AND COALESCE(c.cdr_respuesta,'') NOT LIKE '%"fase":"SIN_RESPUESTA"%'
                AND COALESCE(c.cdr_respuesta,'') NOT LIKE '%"motivo":"El proveedor no confirmó%'
                AND c.fecha_modificacion > NOW() - MAKE_INTERVAL(secs =>
                  COALESCE((SELECT MAX(timeout_ms)/1000 FROM gen_configuracion_sunat WHERE estado=1),60)+60)
              AS emision_en_curso
       FROM ven_comprobante c WHERE c.id = ANY($1::int[])`, [ids],
    );
    return rows;
  }
  constructor(
    private readonly db: DatabaseService,
    private readonly configService: ConfigService,
  ) {}

  listar(filtros: FiltroComprobantesDto) {
    return this.db.callFunctionJson<AuthListResult>('ven_listar_comprobantes', [
      filtros.buscar ?? '',
      filtros.limite ?? 10,
      filtros.offset,
      filtros.idTipoComprobante ?? null,
      filtros.idCliente ?? null,
      filtros.idEstado ?? null,
      filtros.idEstadoSunat ?? null,
      filtros.fechaDesde ?? null,
      filtros.fechaHasta ?? null,
      filtros.serie ?? null,
      filtros.soloActivos === 2 ? null : filtros.soloActivos ?? 1,
    ]);
  }

  async obtenerCompleto(id: number) {
    const result = await this.db.callFunctionJson<ComprobanteCompletoResult>(
      'ven_obtener_comprobante',
      [id],
    );
    if (result.registro) {
      const { rows } = await this.db.query<{ fecha_emision_cpe: string | null }>(
        'SELECT fecha_emision_cpe::text FROM ven_comprobante WHERE id=$1', [id],
      );
      result.registro.fecha_emision_cpe = rows[0]?.fecha_emision_cpe ?? null;
    }
    return result;
  }

  regularizar(id: number, serie: string, fecha: string, verificacion: unknown, cdrEsperado: string | null, numeroEsperado: string, usuario: number) {
    return this.db.callFunctionJson<AuthSingleResult>(
      'ven_regularizar_comprobante', [id, serie, fecha, JSON.stringify(verificacion), cdrEsperado, numeroEsperado, usuario],
    );
  }

  historialCpe(id: number) {
    return this.db.query('SELECT * FROM ven_comprobante_historial_cpe WHERE id_comprobante=$1 ORDER BY id DESC', [id]);
  }

  notasFiscalesCorreccion(id: number) {
    return this.db.query(`SELECT id,serie,numero,serie_original,numero_original,importe,estado,
      payload->>'desMotivo' AS motivo,actualizado_en,
      estado='ACEPTADO' AS pdf_disponible
      FROM ven_cpe_correccion_nota WHERE id_comprobante_original=$1
        AND estado IN ('EN_CURSO','POR_CONFIRMAR','ACEPTADO','RECHAZADO') ORDER BY id`, [id]);
  }

  notaFiscalCorreccion(id: number, idNota: number) {
    return this.db.query('SELECT * FROM ven_cpe_correccion_nota WHERE id_comprobante_original=$1 AND id=$2', [id,idNota]);
  }

  async sincronizarValidez(id: number, validez: { codigo: string; consulta: unknown }, usuario: number | null) {
    if (validez.codigo !== '1') return false;
    const aceptado = await this.resolverIdEstadoSunat('ACEPTADO');
    if (!aceptado) throw new Error('Estado SUNAT ACEPTADO no configurado');
    const { rowCount } = await this.db.query(
      `UPDATE ven_comprobante c SET id_estado_sunat=$3, validez_sunat=$2::jsonb,
         id_usuario_modificacion=$4, fecha_modificacion=NOW()
       FROM gen_lista_opciones tipo
       WHERE c.id=$1 AND c.estado=1 AND tipo.id=c.id_tipo_comprobante
         AND tipo.descripcion IN ('01','03')
         AND NOT EXISTS (SELECT 1 FROM gen_lista_opciones s WHERE s.id=c.id_estado_sunat AND s.nombre='BAJA')
         AND ($2::jsonb)->>'codigo'='1'
         AND ($2::jsonb)->'consulta'->>'codComp'=tipo.descripcion
         AND ($2::jsonb)->'consulta'->>'numeroSerie'=c.serie
         AND ($2::jsonb)->'consulta'->'numero'=to_jsonb(c.numero::numeric)
         AND ($2::jsonb)->'consulta'->'monto'=to_jsonb(c.total_importe)
         AND ($2::jsonb)->'consulta'->>'fechaEmision'=to_char(COALESCE(c.fecha_emision_cpe,c.fecha::date),'DD/MM/YYYY')`,
      [id, JSON.stringify(validez), aceptado, usuario],
    );
    return rowCount === 1;
  }

  async obtenerPorId(id: number) {
    const result = await this.obtenerCompleto(id);
    return adjuntarTributos(this.db, 'percepcion', id, result);
  }

  async listarParaResumenDiario(
    fecha: string,
    idsComprobante?: number[],
  ): Promise<ComprobanteResumenDiarioItem[]> {
    const params: unknown[] = [fecha];
    let idsFilter = '';

    if (idsComprobante?.length) {
      params.push(idsComprobante);
      idsFilter = ` AND c.id = ANY($${params.length}::int[])`;
    }

    const result = await this.db.query<ComprobanteResumenDiarioItem>(
      `SELECT
         c.id,
         tc.descripcion AS codigo_tipo_comprobante,
         tc.nombre AS nombre_tipo_comprobante,
         c.serie,
         c.numero,
         c.fecha::text AS fecha,
         c.id_cliente,
         COALESCE(
           cl.razon_social,
           TRIM(CONCAT_WS(' ', cl.nombres, cl.apellido_paterno, cl.apellido_materno))
         ) AS nombre_cliente,
         cl.numero_documento AS documento_cliente,
         td.nombre AS nombre_tipo_documento_cliente,
         es.nombre AS nombre_estado_sunat,
         mo.descripcion AS codigo_moneda,
         c.valor_venta,
         c.igv,
         c.exonerado,
         c.total_importe,
         tc_origen.descripcion AS codigo_tipo_comprobante_origen,
         co.serie AS serie_comprobante_origen,
         co.numero AS numero_comprobante_origen
       FROM ven_comprobante c
       INNER JOIN gen_lista_opciones tc ON c.id_tipo_comprobante = tc.id
       LEFT JOIN gen_lista_opciones es ON c.id_estado_sunat = es.id
       LEFT JOIN gen_lista_opciones mo ON c.id_moneda = mo.id
       LEFT JOIN cli_clientes cl ON c.id_cliente = cl.id
       LEFT JOIN gen_lista_opciones td ON cl.id_tipo_documento = td.id
       LEFT JOIN ven_comprobante co ON c.id_comprobante_origen = co.id
       LEFT JOIN gen_lista_opciones tc_origen ON co.id_tipo_comprobante = tc_origen.id
       WHERE c.estado = 1
         AND c.fecha::date = $1::date
         AND (
           tc.descripcion = '03'
           OR (tc.descripcion IN ('07', '08') AND UPPER(c.serie) LIKE 'B%')
         )
         AND COALESCE(es.nombre, 'PENDIENTE') IN ('PENDIENTE', 'ACEPTADO')
         AND NOT EXISTS (
           SELECT 1
           FROM ven_resumen_diario_detalle rd
           INNER JOIN ven_resumen_diario r ON rd.id_resumen = r.id
           LEFT JOIN gen_lista_opciones re ON r.id_estado_sunat = re.id
           WHERE rd.id_comprobante = c.id
             AND rd.estado = 1
             AND r.estado = 1
             AND r.fecha = $1::date
             AND COALESCE(re.nombre, 'PENDIENTE') IN ('PENDIENTE', 'ACEPTADO')
         )
         ${idsFilter}
       ORDER BY c.serie, c.numero`,
      params,
    );

    return result.rows;
  }

  async existeResumenDiarioInformado(fecha: string): Promise<boolean> {
    const result = await this.db.query<{ existe: boolean }>(
      `SELECT EXISTS (
         SELECT 1
         FROM ven_resumen_diario r
         LEFT JOIN gen_lista_opciones es ON r.id_estado_sunat = es.id
         WHERE r.estado = 1
           AND r.fecha = $1::date
           AND COALESCE(es.nombre, 'PENDIENTE') IN ('PENDIENTE', 'ACEPTADO')
       ) as existe`,
      [fecha],
    );

    return result.rows[0]?.existe ?? false;
  }

  async resolverIdEstadoSunat(nombreEstado: string) {
    const result = await this.db.query<{ id: number }>(
      `SELECT lo.id
       FROM gen_lista_opciones lo
       INNER JOIN gen_lista l ON lo.id_lista = l.id
       WHERE l.nombre = 'EstadoSunat'
         AND lo.nombre = $1
         AND lo.estado = 1
       LIMIT 1`,
      [nombreEstado],
    );

    return result.rows[0]?.id ?? null;
  }

  async obtenerCodigoUbigeoDistrito(idDistrito: number) {
    const result = await this.db.query<{ codigo_ubigeo: string | null }>(
      `SELECT codigo_ubigeo FROM gen_distrito WHERE id = $1 LIMIT 1`,
      [idDistrito],
    );

    return result.rows[0]?.codigo_ubigeo ?? '';
  }

  async obtenerEmpresaEmisora(): Promise<EmpresaEmisoraRow | null> {
    const defaultRuc =
      this.configService.get<string>('facturacion.defaultRuc') ?? null;

    if (defaultRuc) {
      const byRuc = await this.db.query<EmpresaEmisoraRow>(
        `SELECT e.id, e.ruc, e.razon_social, e.nombre_comercial, e.direccion,
              dist.codigo_ubigeo, dist.nombre AS nombre_distrito,
              prov.nombre AS nombre_provincia, dep.nombre AS nombre_departamento
         FROM gen_empresa e
         LEFT JOIN gen_distrito dist ON dist.id = e.id_distrito
         LEFT JOIN gen_provincia prov ON prov.id = dist.id_provincia
         LEFT JOIN gen_departamento dep ON dep.id = prov.id_departamento
         WHERE e.estado = 1 AND e.ruc = $1
         LIMIT 1`,
        [defaultRuc],
      );

      if (byRuc.rows[0]) return byRuc.rows[0];
    }

    const result = await this.db.query<EmpresaEmisoraRow>(
      `SELECT e.id, e.ruc, e.razon_social, e.nombre_comercial, e.direccion,
              dist.codigo_ubigeo, dist.nombre AS nombre_distrito,
              prov.nombre AS nombre_provincia, dep.nombre AS nombre_departamento
         FROM gen_empresa e
         LEFT JOIN gen_distrito dist ON dist.id = e.id_distrito
         LEFT JOIN gen_provincia prov ON prov.id = dist.id_provincia
         LEFT JOIN gen_departamento dep ON dep.id = prov.id_departamento
         WHERE e.estado = 1
         ORDER BY e.id
       LIMIT 1`,
    );

    return result.rows[0] ?? null;
  }

  obtenerSiguienteNumero(query: SiguienteNumeroQueryDto) {
    return this.db.callFunctionJson<SiguienteNumeroResult>('ven_obtener_siguiente_numero', [
      query.idTipoComprobante,
      query.serie,
    ]);
  }

  crear(dto: CreateComprobantesDto) {
    return this.db.callFunctionJson<AuthSingleResult>('ven_crear_comprobante', [
      dto.idTipoComprobante,
      dto.serie,
      dto.numero ?? null,
      dto.fecha,
      dto.idCliente,
      mapDetallesToJson(dto.detalles),
      dto.idTipoOperacionSunat ?? null,
      dto.idComprobanteOrigen ?? null,
      dto.idMotivoNota ?? null,
      dto.idTipoMovimiento ?? null,
      dto.idTipoVenta ?? null,
      dto.fechaVencimiento ?? null,
      dto.tipoCambio ?? 3.5,
      dto.idSucursal ?? null,
      dto.idAlmacen ?? null,
      dto.idCondicionPago ?? null,
      dto.idMoneda ?? null,
      dto.idMedioPago ?? null,
      dto.glosa ?? null,
      dto.observaciones ?? null,
      dto.periodoContable ?? null,
      dto.operacion ?? null,
      dto.idEstado ?? null,
      mapCuotasToJson(dto.cuotas),
      dto.idUsuarioAuditoria ?? null,
      dto.origenPos ?? null,
      mapEfectosPosToJson(dto.efectosPos),
      dto.pagos ? JSON.stringify(dto.pagos) : null,
      dto.fechaVenta ?? null,
    ]);
  }

  actualizar(id: number, dto: UpdateComprobantesDto) {
    return this.db.callFunctionJson<AuthSingleResult>('ven_actualizar_comprobante', [
      id,
      dto.fecha ?? null,
      dto.idCliente ?? null,
      dto.detalles ? mapDetallesToJson(dto.detalles) : null,
      dto.idTipoOperacionSunat ?? null,
      dto.idComprobanteOrigen ?? null,
      dto.idMotivoNota ?? null,
      dto.idTipoMovimiento ?? null,
      dto.idTipoVenta ?? null,
      dto.fechaVencimiento ?? null,
      dto.tipoCambio ?? null,
      dto.idSucursal ?? null,
      dto.idAlmacen ?? null,
      dto.idCondicionPago ?? null,
      dto.idMoneda ?? null,
      dto.idMedioPago ?? null,
      dto.glosa ?? null,
      dto.observaciones ?? null,
      dto.periodoContable ?? null,
      dto.operacion ?? null,
      dto.idEstado ?? null,
      dto.cuotas !== undefined ? mapCuotasToJson(dto.cuotas) : null,
      dto.idUsuarioAuditoria ?? null,
      dto.origenPos ?? null,
      dto.pagos ? JSON.stringify(dto.pagos) : null,
      dto.motivoCorreccion ?? null,
      dto.versionEsperada ?? null,
      dto.cambiosBalon?.length ? JSON.stringify(dto.cambiosBalon) : null,
    ]);
  }

  cambiarBalonVsd(id: number, dto: CambioBalonVsdDto, usuario: number) {
    return this.db.callFunctionJson<AuthSingleResult>('ven_cambiar_balon_vsd', [id, JSON.stringify(dto), usuario]);
  }

  async operacionesVsd(id: number) {
    const history = await this.db.query(`SELECT id,tipo,motivo,fecha,datos,posterior FROM ven_vsd_operacion WHERE id_comprobante=$1 ORDER BY id DESC`, [id]);
    const balones = await this.db.query(`WITH origen AS (
        SELECT id_balon AS id FROM ven_comprobante_detalle WHERE id_comprobante=$1 AND estado=1 AND id_balon IS NOT NULL
        UNION SELECT pd.id_balon FROM bal_prestamo_detalle pd JOIN bal_prestamo p ON p.id=pd.id_prestamo
          WHERE p.id_comprobante_venta=$1 AND p.estado=1 AND pd.estado=1 AND pd.fecha_devolucion IS NULL AND pd.rol='ENTREGADO'
      ), raices AS (
        SELECT DISTINCT COALESCE((o.datos->>'idBalonOriginal')::integer, origen.id) AS id FROM origen
        LEFT JOIN LATERAL (SELECT datos FROM ven_vsd_operacion WHERE id_comprobante=$1 AND tipo='CAMBIO_BALON'
          AND origen.id IN ((datos->>'idBalonOriginal')::integer,(datos->>'idBalonActual')::integer,(datos->>'idBalonNuevo')::integer)
          ORDER BY id DESC LIMIT 1) o ON true
      ), actuales AS (
        SELECT DISTINCT COALESCE((o.datos->>'idBalonNuevo')::integer, origen.id) AS id
        FROM raices origen LEFT JOIN LATERAL (SELECT datos FROM ven_vsd_operacion
          WHERE id_comprobante=$1 AND tipo='CAMBIO_BALON' AND (datos->>'idBalonOriginal')::integer=origen.id ORDER BY id DESC LIMIT 1) o ON true
      ) SELECT b.id,b.codigo_balon,b.id_tipo_balon,b.id_producto_gas,b.id_propietario,b.id_cliente_propietario,eb.nombre AS estado,
        ven_cantidad_gas_balon_vsd($1,b.id) AS cantidad_salida
      FROM actuales a JOIN bal_balon b ON b.id=a.id LEFT JOIN gen_lista_opciones eb ON eb.id=b.id_estado_balon ORDER BY b.codigo_balon`, [id]);
    return { historial: history.rows, balones: balones.rows };
  }

    eliminar(id: number, idUsuarioAuditoria?: number) {
    return this.db.callFunctionJson<AuthDeleteResult>('ven_eliminar_comprobante', [
      id,
      idUsuarioAuditoria ?? null,
    ]);
  }

  /** Boleta ↔ factura sobre el mismo comprobante, con el siguiente correlativo de la serie destino. */
  convertirTipo(id: number, dto: ConvertirTipoComprobanteDto) {
    return this.db.callFunctionJson<AuthSingleResult>('ven_convertir_tipo_comprobante', [
      id,
      dto.codigoTipoDestino,
      dto.serie?.trim() || null,
      dto.idUsuarioAuditoria ?? null,
    ]);
  }

  registrarCobro(id: number, dto: RegistrarCobroComprobanteDto) {
    return this.db.callFunctionJson<AuthSingleResult>(
      'ven_registrar_cobro_comprobante',
      [id, JSON.stringify(dto.pagos), dto.idUsuarioAuditoria ?? null],
    );
  }

  /**
   * Venta de mostrador sin orden de salida: los cilindros que la venta dejó
   * reservados en PENDIENTE_ENVIO pasan a EN_PODER_CLIENTE (nadie más va a
   * cerrar esa custodia, porque no hay reparto).
   */
  confirmarEntregaMostrador(id: number, idUsuarioAuditoria?: number) {
    return this.db.callFunctionJson<
      AuthSingleResult<{
        id: number;
        balones_actualizados: number;
        bajas_aprobadas: number;
      }>
    >('ven_confirmar_entrega_mostrador', [id, idUsuarioAuditoria ?? null]);
  }

  revertirEfectos(id: number, idUsuarioAuditoria?: number) {
    return this.db.callFunctionJson<{ ok?: boolean; error?: string }>(
      'ven_revertir_efectos_comprobante',
      [id, idUsuarioAuditoria ?? null, false],
    );
  }

  /**
   * NC rechazada por SUNAT: revierte kardex/efectos y soft-borra la NC
   * para liberar el tope de cantidades.
   */
  revertirNcSunatRechazada(id: number, idUsuarioAuditoria?: number) {
    return this.db.callFunctionJson<{ ok?: boolean; error?: string; id?: number }>(
      'ven_revertir_nc_sunat_rechazada',
      [id, idUsuarioAuditoria ?? null],
    );
  }

  /**
   * Candado de sesión + FOR UPDATE: evita doble emisión concurrente al PSE.
   * El caller debe liberar con liberarEmisionLock en finally.
   */
  async reclamarEmision(id: number): Promise<{
    ok: boolean;
    error?: string;
    estadoSunat?: string | null;
    client: Awaited<ReturnType<DatabaseService['getClient']>>;
  }> {
    const client = await this.db.getClient();
    try {
      const lock = await client.query<{ ok: boolean }>(
        'SELECT pg_try_advisory_lock(872016, $1) AS ok',
        [id],
      );

      if (!lock.rows[0]?.ok) {
        client.release();
        return {
          ok: false,
          error: 'Otra emisión está en curso para este comprobante',
          client: null as never,
        };
      }

      await client.query('BEGIN');
      const row = await client.query<{ estado_sunat: string | null }>(
        `SELECT es.nombre AS estado_sunat
         FROM ven_comprobante c
         LEFT JOIN gen_lista_opciones es ON es.id = c.id_estado_sunat
         WHERE c.id = $1 AND c.estado = 1
         FOR UPDATE OF c`,
        [id],
      );
      await client.query('COMMIT');

      const estadoSunat = row.rows[0]?.estado_sunat ?? null;
      if (!row.rows[0]) {
        await client.query('SELECT pg_advisory_unlock(872016, $1)', [id]);
        client.release();
        return {
          ok: false,
          error: `Comprobante ${id} no encontrado`,
          client: null as never,
        };
      }

      if (estadoSunat === 'ACEPTADO' || estadoSunat === 'BAJA') {
        await client.query('SELECT pg_advisory_unlock(872016, $1)', [id]);
        client.release();
        return {
          ok: false,
          error:
            estadoSunat === 'ACEPTADO'
              ? 'El comprobante ya fue aceptado por SUNAT'
              : 'El comprobante está dado de baja',
          estadoSunat,
          client: null as never,
        };
      }

      if (estadoSunat && !['PENDIENTE', 'RECHAZADO', 'NO_APLICA'].includes(estadoSunat)) {
        await client.query('SELECT pg_advisory_unlock(872016, $1)', [id]);
        client.release();
        return {
          ok: false,
          error: `No se puede emitir un comprobante en estado SUNAT ${estadoSunat}`,
          estadoSunat,
          client: null as never,
        };
      }

      return { ok: true, estadoSunat, client };
    } catch (error) {
      try {
        await client.query('SELECT pg_advisory_unlock(872016, $1)', [id]);
      } catch {
        /* ignore */
      }
      client.release();
      throw error;
    }
  }

  async liberarEmisionLock(
    id: number,
    client: Awaited<ReturnType<DatabaseService['getClient']>> | null,
  ) {
    if (!client) return;
    try {
      await client.query('SELECT pg_advisory_unlock(872016, $1)', [id]);
    } finally {
      client.release();
    }
  }

  registrarRespuestaSunat(id: number, dto: RegistrarRespuestaSunatDto, conservarEstadoVenta = false) {
    // Solo el reintento autorizado actualiza evidencia fiscal sin ejecutar la
    // transición financiera del flujo de emisión existente.
    if (conservarEstadoVenta) return this.db.withTransaction(async()=>{
      await this.db.query(
        `UPDATE ven_comprobante c SET
           id_estado_sunat=COALESCE($2::int,c.id_estado_sunat),
           ticket_sunat=COALESCE(NULLIF(TRIM($3::varchar),''),c.ticket_sunat),
           hash_documento=COALESCE(NULLIF(TRIM($4::varchar),''),c.hash_documento),
           xml_firmado=COALESCE($5::text,c.xml_firmado), cdr_respuesta=COALESCE($6::text,c.cdr_respuesta),
           id_usuario_modificacion=$7,fecha_modificacion=NOW()
         WHERE c.id=$1 AND c.estado=1
           AND NOT (ven_cpe_validez_aceptada(c) AND EXISTS (
             SELECT 1 FROM gen_lista_opciones WHERE id=$2 AND nombre IN ('PENDIENTE','RECHAZADO')))
           AND ($2::int IS NULL OR EXISTS (SELECT 1 FROM gen_lista_opciones WHERE id=$2 AND estado=1))`,
        [id,dto.idEstadoSunat??null,dto.ticketSunat??null,dto.hashDocumento??null,dto.xmlFirmado??null,dto.cdrRespuesta??null,dto.idUsuarioAuditoria??null]);
      return this.obtenerCompleto(id);
    });
    return this.db.callFunctionJson<AuthSingleResult<ComprobanteRegistro>>('ven_registrar_respuesta_sunat', [
      id,
      dto.idEstadoSunat ?? null,
      dto.ticketSunat ?? null,
      dto.hashDocumento ?? null,
      dto.xmlFirmado ?? null,
      dto.cdrRespuesta ?? null,
      dto.idUsuarioAuditoria ?? null,
    ]);
  }

  listarResumenDiario(filtros: FiltroResumenDiarioDto) {
    return this.db.callFunctionJson<AuthListResult>('ven_listar_resumen_diario', [
      filtros.buscar ?? '',
      filtros.limite ?? 10,
      filtros.offset,
      filtros.idEstadoSunat ?? null,
      filtros.fechaDesde ?? null,
      filtros.fechaHasta ?? null,
    ]);
  }

  obtenerResumenDiario(id: number) {
    return this.db.callFunctionJson<ResumenDiarioCompletoResult>(
      'ven_obtener_resumen_diario',
      [id],
    );
  }

  obtenerSiguienteCorrelativoResumen(fecha: string) {
    return this.db.callFunctionJson<SiguienteCorrelativoResumenResult>(
      'ven_obtener_siguiente_correlativo_resumen',
      [fecha],
    );
  }

  /**
   * Candado de sesión por fecha (yyyymmdd): cubre correlativo + INSERT local
   * antes de llamar a SUNAT. Mismo namespace 872018 que las funciones SQL.
   */
  async reclamarResumenLock(fecha: string): Promise<{
    ok: boolean;
    error?: string;
    lockKey: number;
    client: Awaited<ReturnType<DatabaseService['getClient']>> | null;
  }> {
    const dia = String(fecha).slice(0, 10).replace(/-/g, '');
    const lockKey = Number(dia);
    if (!Number.isFinite(lockKey) || lockKey < 1) {
      return {
        ok: false,
        error: 'Fecha de resumen inválida para el candado de correlativo',
        lockKey: 0,
        client: null,
      };
    }

    const client = await this.db.getClient();
    try {
      const lock = await client.query<{ ok: boolean }>(
        'SELECT pg_try_advisory_lock(872018, $1) AS ok',
        [lockKey],
      );
      if (!lock.rows[0]?.ok) {
        client.release();
        return {
          ok: false,
          error: 'Otro resumen diario está en curso para esa fecha',
          lockKey,
          client: null,
        };
      }
      return { ok: true, lockKey, client };
    } catch (error) {
      client.release();
      throw error;
    }
  }

  async liberarResumenLock(claim: {
    lockKey: number;
    client: Awaited<ReturnType<DatabaseService['getClient']>> | null;
  }) {
    if (!claim.client) return;
    try {
      await claim.client.query('SELECT pg_advisory_unlock(872018, $1)', [
        claim.lockKey,
      ]);
    } finally {
      claim.client.release();
    }
  }

  crearResumenDiario(params: {
    fecha: string;
    correlativo: string;
    ticketSunat?: string | null;
    idEstadoSunat?: number | null;
    cdrRespuesta?: string | null;
    moneda?: string | null;
    cantidadDocs: number;
    totalImporte: number;
    totalIgv: number;
    totalValorVenta: number;
    idsComprobante: number[];
    idUsuarioAuditoria?: number;
  }) {
    return this.db.callFunctionJson<ResumenDiarioCompletoResult>(
      'ven_crear_resumen_diario',
      [
        params.fecha,
        params.correlativo,
        params.ticketSunat ?? null,
        params.idEstadoSunat ?? null,
        params.cdrRespuesta ?? null,
        params.moneda ?? 'PEN',
        params.cantidadDocs,
        params.totalImporte,
        params.totalIgv,
        params.totalValorVenta,
        JSON.stringify(params.idsComprobante),
        params.idUsuarioAuditoria ?? null,
      ],
    );
  }

  registrarRespuestaResumenDiario(
    id: number,
    dto: {
      idEstadoSunat?: number | null;
      ticketSunat?: string | null;
      cdrRespuesta?: string | null;
      idUsuarioAuditoria?: number;
    },
  ) {
    return this.db.callFunctionJson<ResumenDiarioCompletoResult>(
      'ven_registrar_respuesta_resumen_diario',
      [
        id,
        dto.idEstadoSunat ?? null,
        dto.ticketSunat ?? null,
        dto.cdrRespuesta ?? null,
        dto.idUsuarioAuditoria ?? null,
      ],
    );
  }
}
