import { ApiProperty, ApiPropertyOptional } from '@nestjs/swagger';
import { Transform, Type } from 'class-transformer';
import {
  ArrayMaxSize,
  IsArray,
  IsBoolean,
  IsDateString,
  IsInt,
  IsNotEmpty,
  IsNumber,
  IsOptional,
  IsString,
  MaxLength,
  Min,
  ValidateNested,
} from 'class-validator';
import { MONEY_NUMBER_OPTIONS } from '../../../common/constants/money';
import { AuditoriaDto } from '../../../common/dto/auditoria.dto';
import { FiltroPaginacionDto } from '../../../common/dto/filtro-paginacion.dto';

export class FiltroDevolucionesDto extends FiltroPaginacionDto {
  @ApiPropertyOptional()
  @Type(() => Number)
  @IsOptional()
  @IsInt()
  idCliente?: number;

  @ApiPropertyOptional({ example: '2026-12-01' })
  @IsOptional()
  @IsDateString()
  fechaDesde?: string;

  @ApiPropertyOptional({ example: '2026-12-31' })
  @IsOptional()
  @IsDateString()
  fechaHasta?: string;

  @ApiPropertyOptional({ default: false })
  @IsOptional()
  @Transform(({ value }) => value === true || value === 'true')
  @IsBoolean()
  incluirAnuladas?: boolean;
}

export class LineaDevolucionDto {
  @ApiProperty({ description: 'Línea del comprobante origen' })
  @Type(() => Number)
  @IsInt()
  idComprobanteDetalle!: number;

  @ApiProperty({
    description:
      'Unidades que regresan; en líneas con balón, cantidad de gas que regresa',
  })
  @Type(() => Number)
  @IsNumber()
  @Min(0)
  cantidad!: number;

  @ApiPropertyOptional({
    description: 'Si la línea tiene balón: el balón regresa al almacén',
  })
  @IsOptional()
  @IsBoolean()
  devolverBalon?: boolean;

  @ApiPropertyOptional({
    description:
      'Garantía del balón prestado que se devuelve al cliente (requiere devolverBalon)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsNumber({ maxDecimalPlaces: 2 })
  @Min(0)
  montoGarantia?: number;
}

export class CreateDevolucionDto extends AuditoriaDto {
  @ApiProperty()
  @Type(() => Number)
  @IsInt()
  idComprobante!: number;

  @ApiPropertyOptional({ example: '2026-12-11' })
  @IsOptional()
  @IsDateString()
  fecha?: string;

  @ApiPropertyOptional({ description: 'Almacén donde reingresa la mercadería' })
  @Type(() => Number)
  @IsOptional()
  @IsInt()
  idAlmacen?: number;

  @ApiPropertyOptional()
  @Type(() => Number)
  @IsOptional()
  @IsInt()
  idMotivo?: number;

  @ApiPropertyOptional({ maxLength: 500 })
  @IsOptional()
  @IsString()
  @MaxLength(500)
  observacion?: string;

  @ApiPropertyOptional({
    description:
      'Monto de la devolución: primero cancela deuda, el resto se reembolsa',
  })
  @Type(() => Number)
  @IsOptional()
  @IsNumber(MONEY_NUMBER_OPTIONS)
  @Min(0)
  monto?: number;

  @ApiPropertyOptional({
    description: 'Medio del reembolso (obligatorio si hay reembolso)',
  })
  @Type(() => Number)
  @IsOptional()
  @IsInt()
  idMedioPago?: number;

  @ApiPropertyOptional()
  @Type(() => Number)
  @IsOptional()
  @IsInt()
  idCuentaBancaria?: number;

  @ApiPropertyOptional({ maxLength: 50 })
  @IsOptional()
  @IsString()
  @MaxLength(50)
  numeroOperacion?: string;

  @ApiProperty({ type: () => [LineaDevolucionDto] })
  @IsArray()
  @ArrayMaxSize(200)
  @ValidateNested({ each: true })
  @Type(() => LineaDevolucionDto)
  lineas!: LineaDevolucionDto[];
}

export class AnularDevolucionDto extends AuditoriaDto {
  @ApiProperty({ maxLength: 300 })
  @IsString()
  @IsNotEmpty()
  @MaxLength(300)
  motivo!: string;
}
