import {
  Body,
  Controller,
  Get,
  Param,
  ParseIntPipe,
  Post,
  Query,
  Req,
} from '@nestjs/common';
import { ApiNotFoundResponse, ApiOperation, ApiTags } from '@nestjs/swagger';
import type { Request } from 'express';
import { PermisoBanderas } from '../../../common/constants/permiso-banderas';
import { Permisos } from '../../../common/decorators/permisos.decorator';
import { ApiErrorResponseDto } from '../../../common/dto/api-response.dto';
import type { AuthenticatedUser } from '../../../common/interfaces/authenticated-user.interface';
import {
  AnularDevolucionDto,
  CreateDevolucionDto,
  FiltroDevolucionesDto,
} from '../dto/devoluciones.dto';
import { DevolucionesLogic } from '../logic/devoluciones.logic';

type AuthRequest = Request & { user: AuthenticatedUser };

@ApiTags('Ventas - Devoluciones')
@Controller('devoluciones')
export class DevolucionesController {
  constructor(private readonly logic: DevolucionesLogic) {}

  @Get()
  @Permisos(PermisoBanderas.DEVOLUCIONES_LISTAR)
  @ApiOperation({ summary: 'Listar devoluciones (fecha, cliente, texto)' })
  listar(@Query() filtros: FiltroDevolucionesDto) {
    return this.logic.listar(filtros);
  }

  @Get('comprobante/:idComprobante')
  @Permisos(PermisoBanderas.DEVOLUCIONES_CREAR)
  @ApiOperation({
    summary: 'Líneas devolvibles de un comprobante (máximos, saldo y balones)',
  })
  @ApiNotFoundResponse({ type: () => ApiErrorResponseDto })
  obtenerComprobante(
    @Param('idComprobante', ParseIntPipe) idComprobante: number,
  ) {
    return this.logic.obtenerComprobante(idComprobante);
  }

  @Get(':id')
  @Permisos(PermisoBanderas.DEVOLUCIONES_VER)
  @ApiOperation({ summary: 'Detalle de una devolución (líneas y movimientos)' })
  @ApiNotFoundResponse({ type: () => ApiErrorResponseDto })
  obtenerPorId(@Param('id', ParseIntPipe) id: number) {
    return this.logic.obtenerPorId(id);
  }

  @Post()
  @Permisos(PermisoBanderas.DEVOLUCIONES_CREAR)
  @ApiOperation({
    summary:
      'Registrar devolución: reingresa inventario, cancela deuda y reembolsa',
  })
  crear(@Body() dto: CreateDevolucionDto, @Req() req: AuthRequest) {
    dto.idUsuarioAuditoria = req.user.id;
    return this.logic.crear(dto);
  }

  @Post(':id/anular')
  @Permisos(PermisoBanderas.DEVOLUCIONES_ANULAR)
  @ApiOperation({
    summary: 'Anular devolución (revierte inventario, deuda y caja)',
  })
  @ApiNotFoundResponse({ type: () => ApiErrorResponseDto })
  anular(
    @Param('id', ParseIntPipe) id: number,
    @Body() dto: AnularDevolucionDto,
    @Req() req: AuthRequest,
  ) {
    dto.idUsuarioAuditoria = req.user.id;
    return this.logic.anular(id, dto);
  }
}
