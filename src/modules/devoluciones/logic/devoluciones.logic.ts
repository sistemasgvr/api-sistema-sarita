import { Injectable } from '@nestjs/common';
import {
  mapListResult,
  mapSingleResult,
} from '../../../common/helpers/auth-response.helper';
import {
  AnularDevolucionDto,
  CreateDevolucionDto,
  FiltroDevolucionesDto,
} from '../dto/devoluciones.dto';
import { DevolucionesModel } from '../models/devoluciones.model';

@Injectable()
export class DevolucionesLogic {
  constructor(private readonly model: DevolucionesModel) {}

  async listar(filtros: FiltroDevolucionesDto) {
    const result = await this.model.listar(filtros);
    return mapListResult(result, filtros);
  }

  async obtenerPorId(id: number) {
    const result = await this.model.obtenerPorId(id);
    return mapSingleResult(result, `Devolución ${id} no encontrada`);
  }

  async obtenerComprobante(idComprobante: number) {
    const result = await this.model.obtenerComprobante(idComprobante);
    return mapSingleResult(
      result,
      `Comprobante ${idComprobante} no encontrado`,
    );
  }

  async crear(dto: CreateDevolucionDto) {
    const result = await this.model.crear(dto);
    return mapSingleResult(result, 'No se pudo registrar la devolución');
  }

  async anular(id: number, dto: AnularDevolucionDto) {
    const result = await this.model.anular(id, dto);
    return mapSingleResult(result, `Devolución ${id} no encontrada`);
  }
}
