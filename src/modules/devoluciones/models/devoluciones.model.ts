import { Injectable } from '@nestjs/common';
import {
  AuthListResult,
  AuthSingleResult,
} from '../../../common/interfaces/auth-db.interface';
import { DatabaseService } from '../../../database/database.service';
import {
  AnularDevolucionDto,
  CreateDevolucionDto,
  FiltroDevolucionesDto,
} from '../dto/devoluciones.dto';

@Injectable()
export class DevolucionesModel {
  constructor(private readonly db: DatabaseService) {}

  listar(filtros: FiltroDevolucionesDto) {
    return this.db.callFunctionJson<AuthListResult>('ven_listar_devoluciones', [
      filtros.buscar?.trim() || null,
      filtros.limite ?? 10,
      filtros.offset,
      filtros.idCliente ?? null,
      filtros.fechaDesde ?? null,
      filtros.fechaHasta ?? null,
      filtros.incluirAnuladas ?? false,
    ]);
  }

  obtenerPorId(id: number) {
    return this.db.callFunctionJson<AuthSingleResult>(
      'ven_obtener_devolucion',
      [id],
    );
  }

  obtenerComprobante(idComprobante: number) {
    return this.db.callFunctionJson<AuthSingleResult>(
      'ven_obtener_comprobante_para_devolucion',
      [idComprobante],
    );
  }

  crear(dto: CreateDevolucionDto) {
    const datos = {
      idComprobante: dto.idComprobante,
      fecha: dto.fecha ?? null,
      idAlmacen: dto.idAlmacen ?? null,
      idMotivo: dto.idMotivo ?? null,
      observacion: dto.observacion ?? null,
      monto: dto.monto ?? 0,
      idMedioPago: dto.idMedioPago ?? null,
      idCuentaBancaria: dto.idCuentaBancaria ?? null,
      numeroOperacion: dto.numeroOperacion ?? null,
      lineas: (dto.lineas ?? []).map((linea) => ({
        idComprobanteDetalle: linea.idComprobanteDetalle,
        cantidad: linea.cantidad,
        devolverBalon: linea.devolverBalon ?? false,
        montoGarantia: linea.montoGarantia ?? 0,
      })),
    };
    return this.db.callFunctionJson<AuthSingleResult>('ven_crear_devolucion', [
      JSON.stringify(datos),
      dto.idUsuarioAuditoria ?? null,
    ]);
  }

  anular(id: number, dto: AnularDevolucionDto) {
    return this.db.callFunctionJson<AuthSingleResult>('ven_anular_devolucion', [
      id,
      dto.motivo,
      dto.idUsuarioAuditoria ?? null,
    ]);
  }
}
