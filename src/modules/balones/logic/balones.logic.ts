import { BadRequestException, Injectable, Logger } from '@nestjs/common';
import { PermisoBanderas } from '../../../common/constants/permiso-banderas';
import {
  mapDeleteResult,
  mapListResult,
  mapSingleResult,
} from '../../../common/helpers/auth-response.helper';
import { FiltroPaginacionDto } from '../../../common/dto/filtro-paginacion.dto';
import {
  TipoNotificacion,
  TipoReferenciaNotificacion,
} from '../../notificaciones/constants/tipo-notificacion';
import { NotificacionesLogic } from '../../notificaciones/logic/notificaciones.logic';
import {
  CreateBalonesDto,
  AprobarBajaBalonDto,
  DarBajaBalonDto,
  FiltroBalonesDto,
  FiltroEstadoHistorialDto,
  FiltroPhHistorialDto,
  FiltroBalonesPropietarioDto,
  FiltroStockGasDto,
  RechazarBajaBalonDto,
  RegistrarPhHistorialDto,
  RestaurarBalonDto,
  UpdateBalonesDto,
} from '../dto/balones.dto';
import { BalonesModel } from '../models/balones.model';
import { BalonEtiquetaPdfGenerator } from '../services/balon-etiqueta-pdf.generator';
import { ResponseHelper } from '../../../common/helpers/response.helper';

@Injectable()
export class BalonesLogic {
  private readonly logger = new Logger(BalonesLogic.name);

  constructor(
    private readonly model: BalonesModel,
    private readonly notificacionesLogic: NotificacionesLogic,
    private readonly etiquetaPdf: BalonEtiquetaPdfGenerator,
  ) {}

  async listar(filtros: FiltroBalonesDto) {
    const result = await this.model.listar(filtros);
    return mapListResult(result, filtros);
  }

  async listarStockGas(filtros: FiltroStockGasDto) {
    const result = await this.model.listarStockGas(filtros);
    const pagina = filtros.pagina ?? 1;
    const limite = filtros.limite ?? 10;

    return ResponseHelper.paginated(result.registros ?? [], {
      pagina,
      limite,
      total: Number(result.total ?? 0),
      resumen: (result.resumen ?? null) as Record<string, unknown> | null,
    });
  }

  async reportePropietario(filtros: FiltroBalonesPropietarioDto) {
    const result = await this.model.reportePropietario(filtros);
    const pagina = filtros.pagina ?? 1;
    const limite = filtros.limite ?? 50;

    return ResponseHelper.paginated(result.registros ?? [], {
      pagina,
      limite,
      total: Number(result.total ?? 0),
      resumen: (result.resumen ?? null) as Record<string, unknown> | null,
    });
  }

  async obtenerPorId(id: number) {
    const result = await this.model.obtenerPorId(id);
    return mapSingleResult(result, `Balón ${id} no encontrado`);
  }

  async generarEtiquetaPdf(id: number) {
    const balon = mapSingleResult(
      await this.model.obtenerEtiqueta(id),
      `Balón ${id} no encontrado`,
    );
    const buffer = await this.etiquetaPdf.generar(balon);
    return { buffer, filename: `ETIQUETA-${balon.codigo_balon.trim()}.pdf` };
  }

  async crear(dto: CreateBalonesDto) {
    const result = await this.model.crear(dto);
    return mapSingleResult(result, 'No se pudo crear el registro');
  }

  async actualizar(id: number, dto: UpdateBalonesDto) {
    const result = await this.model.actualizar(id, dto);
    return mapSingleResult(result, `Balón ${id} no encontrado`);
  }

  /**
   * Procesos abiertos del cilindro (reparto/recojo, reserva de venta u orden, recarga,
   * mantenimiento, préstamo, ruta, baja) y contexto de su estado actual.
   */
  async listarProcesosPendientes(idBalon: number) {
    const result = await this.model.listarProcesosPendientes(idBalon);

    if (result.error) {
      throw new BadRequestException(result.error);
    }

    return {
      procesos: result.registros ?? [],
      contexto: result.contexto ?? null,
    };
  }

  async eliminar(id: number, idUsuarioAuditoria?: number) {
    const result = await this.model.eliminar(id, idUsuarioAuditoria);
    return mapDeleteResult(result, `Balón ${id} no encontrado`);
  }

  async listarPhHistorial(idBalon: number, filtros: FiltroPhHistorialDto) {
    const result = await this.model.listarPhHistorial(idBalon, filtros);
    return mapListResult(result, filtros);
  }

  async registrarPhHistorial(idBalon: number, dto: RegistrarPhHistorialDto) {
    const result = await this.model.registrarPhHistorial(idBalon, dto);
    return mapSingleResult(
      result,
      'No se pudo registrar la prueba hidrostática',
    );
  }

  async obtenerBajaPorBalon(idBalon: number) {
    const result = await this.model.obtenerBajaPorBalon(idBalon);

    if (result.error) {
      throw new BadRequestException(result.error);
    }

    return result.registro ?? null;
  }

  async darBaja(idBalon: number, dto: DarBajaBalonDto) {
    const result = await this.model.darBaja(idBalon, dto);
    const registro = mapSingleResult(
      result,
      'No se pudo registrar la solicitud de baja',
    ) as Record<string, unknown>;

    void this.notificarSolicitudBajaCilindro(registro, dto).catch(
      (error: unknown) => {
        this.logger.warn(
          `No se pudo notificar baja de cilindro: ${
            error instanceof Error ? error.message : String(error)
          }`,
        );
      },
    );

    return registro;
  }

  async listarSolicitudesBaja(filtros: FiltroPaginacionDto) {
    const result = await this.model.listarSolicitudesBaja(filtros);
    return mapListResult(result, filtros);
  }

  async aprobarBaja(idBaja: number, dto: AprobarBajaBalonDto) {
    const result = await this.model.aprobarBaja(idBaja, dto);
    const registro = mapSingleResult(
      result,
      'No se pudo aprobar la solicitud de baja',
    ) as Record<string, unknown>;

    void this.notificarResultadoBajaCilindro(
      registro,
      'aprobada',
      dto.idUsuarioAuditoria,
    ).catch((error: unknown) => {
      this.logger.warn(
        `No se pudo notificar aprobación de baja: ${
          error instanceof Error ? error.message : String(error)
        }`,
      );
    });

    return registro;
  }

  async rechazarBaja(idBaja: number, dto: RechazarBajaBalonDto) {
    const result = await this.model.rechazarBaja(idBaja, dto);
    const registro = mapSingleResult(
      result,
      'No se pudo rechazar la solicitud de baja',
    ) as Record<string, unknown>;

    void this.notificarResultadoBajaCilindro(
      registro,
      'rechazada',
      dto.idUsuarioAuditoria,
    ).catch((error: unknown) => {
      this.logger.warn(
        `No se pudo notificar rechazo de baja: ${
          error instanceof Error ? error.message : String(error)
        }`,
      );
    });

    return registro;
  }

  async listarEstadoHistorial(
    idBalon: number,
    filtros: FiltroEstadoHistorialDto,
  ) {
    const result = await this.model.listarEstadoHistorial(idBalon, filtros);
    return mapListResult(result, filtros);
  }

  async restaurar(idBalon: number, dto: RestaurarBalonDto) {
    const result = await this.model.restaurar(idBalon, dto);
    return mapSingleResult(result, 'No se pudo reactivar el cilindro');
  }

  private async notificarResultadoBajaCilindro(
    registro: Record<string, unknown>,
    resultado: 'aprobada' | 'rechazada',
    idUsuarioAuditoria?: number,
  ) {
    const idSolicitante = Number(registro.id_usuario_solicita);
    if (!Number.isInteger(idSolicitante) || idSolicitante <= 0) return;

    const idBaja = Number(registro.id);
    const codigo = String(registro.codigo_balon ?? registro.id_balon ?? 'N/D');
    const aprobada = resultado === 'aprobada';
    const hoy = new Date().toISOString().slice(0, 10);

    await this.notificacionesLogic.crearYEmitir({
      idUsuario: idSolicitante,
      codigoTipo: aprobada
        ? TipoNotificacion.BAJA_CILINDRO_APROBADA
        : TipoNotificacion.BAJA_CILINDRO_RECHAZADA,
      titulo: aprobada
        ? 'Baja de cilindro aprobada'
        : 'Baja de cilindro rechazada',
      mensaje: aprobada
        ? `Tu solicitud de baja del cilindro ${codigo} fue aprobada.`
        : `Tu solicitud de baja del cilindro ${codigo} fue rechazada.${
            registro.observacion ? ` Motivo: ${registro.observacion}` : ''
          }`,
      payload: {
        idBaja,
        idBalon: registro.id_balon,
        codigoBalon: registro.codigo_balon,
        estadoAprobacion: registro.estado_aprobacion,
      },
      idReferencia: idBaja,
      tipoReferencia: TipoReferenciaNotificacion.BALON,
      claveDedupe: `BAJA_CILINDRO_${aprobada ? 'APROBADA' : 'RECHAZADA'}:${idBaja}:${hoy}`,
      idUsuarioAuditoria,
    });
  }

  private async notificarSolicitudBajaCilindro(
    registro: Record<string, unknown>,
    dto: DarBajaBalonDto,
  ) {
    const idBaja = Number(registro.id);
    const codigo = String(registro.codigo_balon ?? registro.id_balon ?? 'N/D');
    const solicitante = String(
      registro.nombre_usuario_solicita ?? 'Un usuario',
    );
    const motivo = String(registro.nombre_motivo_baja ?? 'Sin motivo');
    const hoy = new Date().toISOString().slice(0, 10);

    await this.notificacionesLogic.notificarPorPermiso({
      permiso: PermisoBanderas.BAJAS_BALON_APROBAR,
      codigoTipo: TipoNotificacion.BAJA_CILINDRO_SOLICITADA,
      titulo: 'Solicitud de baja de cilindro',
      mensaje: `${solicitante} solicitó baja del cilindro ${codigo} (motivo: ${motivo}).`,
      payload: {
        idBaja,
        idBalon: registro.id_balon,
        codigoBalon: registro.codigo_balon,
        idMotivoBaja: registro.id_motivo_baja,
        nombreMotivoBaja: registro.nombre_motivo_baja,
        idUsuarioSolicita: registro.id_usuario_solicita,
      },
      idReferencia: idBaja,
      tipoReferencia: TipoReferenciaNotificacion.BALON,
      claveDedupePrefix: `BAJA_CILINDRO_SOLICITADA:${idBaja}:${hoy}`,
      excluirUsuarioId: dto.idUsuarioSolicita ?? dto.idUsuarioAuditoria,
      idUsuarioAuditoria: dto.idUsuarioAuditoria ?? dto.idUsuarioSolicita,
      soloAdmins: true,
    });
  }
}
