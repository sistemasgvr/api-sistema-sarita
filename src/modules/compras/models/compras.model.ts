import { gasLlegadosAJson } from '../../../common/dto/gas-cilindro.dto';
import { adjuntarTributos } from '../../../common/helpers/tributos-vinculados.helper';
import { Injectable } from '@nestjs/common';
import {
  AuthDeleteResult,
  AuthListResult,
  AuthSingleResult,
} from '../../../common/interfaces/auth-db.interface';
import { DatabaseService } from '../../../database/database.service';
import {
  ActualizarCompraCabeceraDto,
  ActualizarCompraDetalleDto,
  AsignarCilindrosCompraDto,
  CreateCompraDetalleDto,
  CreateCompraDetalleLineaDto,
  CreateCompraDto,
  FiltroComprasDto,
  RegistrarBalonesCompraDto,
} from '../dto/compras.dto';

function mapDetallesToJson(detalles: CreateCompraDetalleDto[]) {
  return JSON.stringify(
    detalles.map((d) => ({
      id_producto: d.idProducto,
      cantidad: d.cantidad,
      precio_unitario: d.precioUnitario ?? 0,
      id_clasificacion_gasto: d.idClasificacionGasto ?? null,
      descripcion: d.descripcion ?? null,
      id_unidad_medida: d.idUnidadMedida ?? null,
      id_almacen: d.idAlmacen ?? null,
      ...(d.afectaStock !== undefined ? { afecta_stock: d.afectaStock } : {}),
    })),
  );
}

@Injectable()
export class ComprasModel {
  constructor(private readonly db: DatabaseService) {}

  listar(filtros: FiltroComprasDto) {
    return this.db.callFunctionJson<AuthListResult>('com_listar_compras', [
      filtros.buscar ?? '',
      filtros.limite ?? 10,
      filtros.offset,
      filtros.idProveedor ?? null,
      filtros.idAlmacen ?? null,
      filtros.fechaDesde ?? null,
      filtros.fechaHasta ?? null,
      filtros.estado ?? null,
      filtros.idTipoRegistro ?? null,
      filtros.idCategoriaGasto ?? null,
      filtros.sinComprobante ?? null,
    ]);
  }

  registrarBalones(id: number, dto: RegistrarBalonesCompraDto) {
    return this.db.callFunctionJson<{
      error: string | null;
      registro: {
        creados: number;
        id_balones: number[];
        gas_ingresado: number;
      } | null;
    }>('com_registrar_balones_compra', [
      id,
      JSON.stringify(
        dto.balones.map((balon) => ({
          codigo_balon: balon.codigoBalon,
          numero_serie: balon.numeroSerie ?? null,
          id_tipo_balon: balon.idTipoBalon,
          id_producto_gas: balon.idProductoGas ?? null,
          id_marca_cilindro: balon.idMarcaCilindro ?? null,
          fecha_fabricacion: balon.fechaFabricacion ?? null,
          fecha_ultima_prueba_hidrostatica:
            balon.fechaUltimaPruebaHidrostatica ?? null,
          cantidad_gas: balon.cantidadGas ?? null,
        })),
      ),
      dto.idUsuarioAuditoria ?? null,
    ]);
  }

  async obtenerPorId(id: number) {
    const result = await this.db.callFunctionJson<AuthSingleResult>(
      'com_obtener_compra',
      [id],
    );
    return adjuntarTributos(this.db, 'retencion', id, result);
  }

  crear(dto: CreateCompraDto) {
    return this.db.callFunctionJson<AuthSingleResult>('com_crear_compra', [
      dto.idTipoComprobante ?? null,
      dto.serie ?? null,
      dto.numero ?? null,
      dto.fecha,
      dto.idProveedor ?? null,
      dto.idAlmacen ?? null,
      mapDetallesToJson(dto.detalles ?? []),
      dto.idComprobanteReferencia ?? null,
      dto.idRecargaPlanta ?? null,
      dto.idTipoRegistro ?? null,
      dto.idCategoriaGasto ?? null,
      dto.idSucursal ?? null,
      dto.idMoneda ?? null,
      dto.idCondicionPago ?? null,
      dto.declararSunat ?? false,
      dto.glosa ?? null,
      dto.idUsuarioAuditoria ?? null,
      dto.guardarBalonesAlmacen ?? false,
      dto.fechaLlegadaAlmacen ?? null,
      dto.lote ?? null,
      dto.fechaVencimientoLote ?? null,
      dto.fechaPruebaHidrostatica ?? null,
      dto.serieGuiaIngreso ?? null,
      dto.numeroGuiaIngreso ?? null,
      dto.fechaVencimiento ?? null,
      dto.cuotas?.length
        ? JSON.stringify(
            dto.cuotas.map((c) => ({
              fechaPago: c.fechaPago,
              monto: c.monto ?? null,
            })),
          )
        : null,
      dto.idMedioPago ?? null,
      dto.idCuentaBancaria ?? null,
      dto.numeroOperacion ?? null,
      dto.porcentajeIgv ?? null,
      dto.fechaEmision ?? null,
      dto.balonesCubiertos ?? null,
      dto.balonesLlegados ?? null,
      gasLlegadosAJson(dto.gasLlegados),
    ]);
  }

  asignarCilindros(id: number, dto: AsignarCilindrosCompraDto) {
    return this.db.callFunctionJson<AuthSingleResult>(
      'com_asignar_cilindros_compra',
      [id, dto.balones, dto.idUsuarioAuditoria ?? null],
    );
  }

  actualizarCabecera(id: number, dto: ActualizarCompraCabeceraDto) {
    return this.db.callFunctionJson<AuthSingleResult>(
      'com_actualizar_compra_cabecera',
      [
        id,
        dto.glosa ?? null,
        dto.idCondicionPago ?? null,
        dto.idCategoriaGasto ?? null,
        dto.declararSunat ?? null,
        dto.idUsuarioAuditoria ?? null,
        dto.fechaVencimiento ?? null,
        dto.cuotas?.length
          ? JSON.stringify(
              dto.cuotas.map((c) => ({
                fechaPago: c.fechaPago,
                monto: c.monto ?? null,
              })),
            )
          : null,
        dto.idMedioPago ?? null,
        dto.idCuentaBancaria ?? null,
        dto.numeroOperacion ?? null,
        dto.porcentajeIgv ?? null,
        dto.fecha ?? null,
        dto.fechaEmision || null,
        // null = vaciar el tipo (la función lo recibe como 0); undefined = conservar.
        dto.idTipoComprobante === null ? 0 : (dto.idTipoComprobante ?? null),
        dto.serie ?? null,
        dto.numero ?? null,
        // fechaEmision null o '' = vaciarla (la compra vuelve a "pendiente de comprobante").
        dto.fechaEmision === null || dto.fechaEmision === '',
      ],
    );
  }

  crearDetalle(idComprobante: number, dto: CreateCompraDetalleLineaDto) {
    return this.db.callFunctionJson<AuthSingleResult>(
      'com_crear_compra_detalle',
      [
        idComprobante,
        dto.idProducto,
        dto.cantidad,
        dto.precioUnitario ?? 0,
        dto.idClasificacionGasto ?? null,
        dto.descripcion ?? null,
        dto.idUnidadMedida ?? null,
        dto.idAlmacen ?? null,
        dto.idUsuarioAuditoria ?? null,
      ],
    );
  }

  actualizarDetalle(idDetalle: number, dto: ActualizarCompraDetalleDto) {
    return this.db.callFunctionJson<AuthSingleResult>(
      'com_actualizar_compra_detalle',
      [
        idDetalle,
        dto.cantidad ?? null,
        dto.precioUnitario ?? null,
        dto.idUsuarioAuditoria ?? null,
      ],
    );
  }

  eliminarDetalle(idDetalle: number, idUsuarioAuditoria?: number) {
    return this.db.callFunctionJson<AuthDeleteResult>(
      'com_eliminar_compra_detalle',
      [idDetalle, idUsuarioAuditoria ?? null],
    );
  }

  anular(id: number, idUsuarioAuditoria?: number) {
    return this.db.callFunctionJson<AuthDeleteResult>('com_anular_compra', [
      id,
      idUsuarioAuditoria ?? null,
    ]);
  }

  listarAdjuntos(idCompra: number) {
    return this.db.callFunctionJson<{ registros?: unknown[] }>(
      'com_listar_adjuntos_compra',
      [idCompra],
    );
  }

  agregarAdjunto(
    idCompra: number,
    idArchivo: number,
    descripcion: string | null,
    idUsuarioAuditoria?: number,
  ) {
    return this.db.callFunctionJson<AuthSingleResult>(
      'com_agregar_adjunto_compra',
      [idCompra, idArchivo, descripcion, idUsuarioAuditoria ?? null],
    );
  }

  eliminarAdjunto(
    idCompra: number,
    idAdjunto: number,
    idUsuarioAuditoria?: number,
  ) {
    return this.db.callFunctionJson<AuthDeleteResult>(
      'com_eliminar_adjunto_compra',
      [idCompra, idAdjunto, idUsuarioAuditoria ?? null],
    );
  }
}
