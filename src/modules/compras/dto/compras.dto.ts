import { ApiProperty, ApiPropertyOptional } from '@nestjs/swagger';
import { Transform, Type } from 'class-transformer';
import {
  ArrayNotEmpty,
  IsArray,
  IsBoolean,
  IsDateString,
  IsInt,
  IsNotEmpty,
  IsNumber,
  IsOptional,
  IsString,
  Max,
  MaxLength,
  Min,
  ValidateNested,
} from 'class-validator';
import {
  MONEY_NUMBER_OPTIONS,
  PRECIO_UNITARIO_NUMBER_OPTIONS,
} from '../../../common/constants/money';
import { AuditoriaDto } from '../../../common/dto/auditoria.dto';
import { GasCilindroDto } from '../../../common/dto/gas-cilindro.dto';
import { FiltroPaginacionDto } from '../../../common/dto/filtro-paginacion.dto';

function toOptionalBoolean(value: unknown) {
  if (value === 'true' || value === true) return true;
  if (value === 'false' || value === false) return false;
  return undefined;
}

export class FiltroComprasDto extends FiltroPaginacionDto {
  @ApiPropertyOptional({
    description:
      'true = solo compras pendientes de comprobante (sin serie, número o fecha de emisión); false = solo las que lo tienen completo',
  })
  @Transform(({ value }) => toOptionalBoolean(value))
  @IsOptional()
  @IsBoolean()
  sinComprobante?: boolean;

  @ApiPropertyOptional({ description: 'Filtrar desde la fecha (YYYY-MM-DD)' })
  @IsOptional()
  @IsDateString()
  fechaDesde?: string;

  @ApiPropertyOptional({ description: 'Filtrar hasta la fecha (YYYY-MM-DD)' })
  @IsOptional()
  @IsDateString()
  fechaHasta?: string;

  @ApiPropertyOptional({ example: 1, description: 'ID del proveedor' })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idProveedor?: number;

  @ApiPropertyOptional({ example: 1, description: 'ID del almacén' })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idAlmacen?: number;

  @ApiPropertyOptional({
    example: 1,
    description: 'Estado (1=activo, 0=anulado)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  estado?: number;

  @ApiPropertyOptional({
    description: 'ID de gen_lista_opciones (lista TipoRegistroCompra)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idTipoRegistro?: number;

  @ApiPropertyOptional({
    description: 'ID de gen_lista_opciones (lista CategoriaGasto)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idCategoriaGasto?: number;
}

export class CompraCuotaDto {
  @ApiProperty({
    example: '2026-08-15',
    description: 'Fecha de vencimiento de la cuota',
  })
  @IsDateString()
  fechaPago!: string;

  @ApiPropertyOptional({ example: 150.5 })
  @IsOptional()
  @Type(() => Number)
  @IsNumber(MONEY_NUMBER_OPTIONS)
  @Min(0)
  monto?: number;
}

export class CreateCompraDetalleDto {
  @ApiPropertyOptional({
    example: 1,
    description: 'ID de clasificación de gasto en 3 niveles',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idClasificacionGasto?: number;

  @ApiProperty({ example: 1, description: 'ID del producto' })
  @Type(() => Number)
  @IsInt()
  @IsNotEmpty()
  idProducto!: number;

  @ApiPropertyOptional({ example: 'Recarga de gas oxígeno 10m3' })
  @IsOptional()
  @IsString()
  @MaxLength(300)
  descripcion?: string;

  @ApiPropertyOptional({ example: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idUnidadMedida?: number;

  @ApiProperty({ example: 10 })
  @Type(() => Number)
  @IsNumber()
  cantidad!: number;

  @ApiPropertyOptional({
    example: 45.5,
    description:
      'Precio unitario con IGV. Admite hasta 6 decimales: el frontend puede enviarlo derivado del importe total de la línea (importe / cantidad).',
  })
  @IsOptional()
  @Type(() => Number)
  @IsNumber(PRECIO_UNITARIO_NUMBER_OPTIONS)
  @Min(0)
  precioUnitario?: number;

  @ApiPropertyOptional({
    example: 1,
    description: 'Almacén de la línea (por defecto el de la cabecera)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idAlmacen?: number;

  @ApiPropertyOptional({
    example: false,
    description:
      'Si false, no genera INGRESO (p.ej. costo de recarga en planta). Si se omite, usa el flag del producto.',
  })
  @IsOptional()
  @IsBoolean()
  afectaStock?: boolean;
}

export class CreateCompraDto extends AuditoriaDto {
  @ApiPropertyOptional({ example: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idTipoComprobante?: number;

  @ApiPropertyOptional({ example: 'F001', maxLength: 10 })
  @IsOptional()
  @IsString()
  @MaxLength(10)
  serie?: string;

  @ApiPropertyOptional({ example: '00001234', maxLength: 15 })
  @IsOptional()
  @IsString()
  @MaxLength(15)
  numero?: string;

  @ApiProperty({
    example: '2026-07-22',
    description:
      'Fecha de gasto: día en que salió el dinero; el pago se registra en la caja de ese día',
  })
  @IsDateString()
  @IsNotEmpty()
  fecha!: string;

  @ApiPropertyOptional({
    example: '2026-07-20',
    description:
      'Fecha de emisión del comprobante del proveedor; vacía = pendiente de comprobante',
  })
  @IsOptional()
  @IsDateString()
  fechaEmision?: string;

  @ApiProperty({
    example: 1,
    description: 'ID del proveedor (cli_clientes)',
  })
  @IsNotEmpty({ message: 'El proveedor es obligatorio' })
  @Type(() => Number)
  @IsInt()
  idProveedor!: number;

  @ApiPropertyOptional({ example: 1, description: 'Almacén por defecto' })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idAlmacen?: number;

  @ApiPropertyOptional({
    example: 1,
    description: 'ID de la compra anulada que se corrige',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idComprobanteReferencia?: number;

  @ApiPropertyOptional({
    example: 1,
    description: 'ID de la orden de recarga en planta externa vinculada',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idRecargaPlanta?: number;

  @ApiPropertyOptional({
    example: false,
    description:
      'Si true y hay idRecargaPlanta: registra el retorno de los cilindros al almacén (ENTRADA_PLANTA_EXTERNA). Si la orden ya tiene el retorno registrado se ignora: la compra solo se vincula y el gas se ajusta a lo facturado.',
  })
  @IsOptional()
  @IsBoolean()
  guardarBalonesAlmacen?: boolean;

  @ApiPropertyOptional({
    example: '2026-08-12',
    description:
      'Fecha de llegada al almacén (retorno físico). Solo aplica junto con guardarBalonesAlmacen.',
  })
  @IsOptional()
  @IsDateString()
  fechaLlegadaAlmacen?: string;

  @ApiPropertyOptional({
    example: 'LOTE-2026-01',
    description: 'Lote del protocolo de planta',
  })
  @IsOptional()
  @IsString()
  @MaxLength(100)
  lote?: string;

  @ApiPropertyOptional({ example: '2027-08-12' })
  @IsOptional()
  @IsDateString()
  fechaVencimientoLote?: string;

  @ApiPropertyOptional({ example: '2026-08-12' })
  @IsOptional()
  @IsDateString()
  fechaPruebaHidrostatica?: string;

  @ApiPropertyOptional({
    example: 'T001',
    description:
      'Serie de la GRE con la que el proveedor devuelve los cilindros (referencial; se guarda en la orden)',
  })
  @IsOptional()
  @IsString()
  @MaxLength(10)
  serieGuiaIngreso?: string;

  @ApiPropertyOptional({ example: '00000002' })
  @IsOptional()
  @IsString()
  @MaxLength(15)
  numeroGuiaIngreso?: string;

  @ApiPropertyOptional({
    example: 1,
    description: 'ID tipo de registro (COMPRA/GASTO)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idTipoRegistro?: number;

  @ApiPropertyOptional({ example: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idCategoriaGasto?: number;

  @ApiPropertyOptional({ example: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idSucursal?: number;

  @ApiPropertyOptional({ example: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idMoneda?: number;

  @ApiPropertyOptional({ example: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idCondicionPago?: number;

  @ApiPropertyOptional({ example: true })
  @IsOptional()
  @IsBoolean()
  declararSunat?: boolean;

  @ApiPropertyOptional({ maxLength: 500 })
  @IsOptional()
  @IsString()
  @MaxLength(500)
  glosa?: string;

  @ApiPropertyOptional({
    example: '2026-10-12',
    description: 'Vencimiento CxP si la condición es crédito (un solo pago)',
  })
  @IsOptional()
  @IsDateString()
  fechaVencimiento?: string;

  @ApiPropertyOptional({
    type: [CompraCuotaDto],
    description: 'Plan de cuotas personalizado (fechas/montos) para la CxP',
  })
  @IsOptional()
  @IsArray()
  @ValidateNested({ each: true })
  @Type(() => CompraCuotaDto)
  cuotas?: CompraCuotaDto[];

  @ApiPropertyOptional({
    example: 1,
    description: 'Medio de pago (compra al contado)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idMedioPago?: number;

  @ApiPropertyOptional({
    description:
      'Cuenta bancaria de la empresa de la que sale el dinero. Obligatoria cuando el medio de pago la exige.',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idCuentaBancaria?: number;

  @ApiPropertyOptional({ maxLength: 80 })
  @IsOptional()
  @IsString()
  @MaxLength(80)
  numeroOperacion?: string;

  @ApiPropertyOptional({
    example: 18,
    minimum: 0,
    maximum: 100,
    description:
      'Porcentaje de IGV de la compra (0 a 100, 2 decimales). Por defecto 18.',
  })
  @IsOptional()
  @Type(() => Number)
  @IsNumber({ maxDecimalPlaces: 2 })
  @Min(0)
  @Max(100)
  porcentajeIgv?: number;

  @ApiPropertyOptional({
    type: [CreateCompraDetalleDto],
    description:
      'Líneas del detalle de compra (opcional: se pueden agregar después)',
  })
  @IsOptional()
  @IsArray()
  @ValidateNested({ each: true })
  @Type(() => CreateCompraDetalleDto)
  detalles?: CreateCompraDetalleDto[];

  @ApiPropertyOptional({
    type: [Number],
    description:
      'Recarga externa: ids de los cilindros de la guía que cubre este comprobante. Sin enviar = todos los que aún no tienen comprobante.',
  })
  @IsOptional()
  @IsArray()
  @ArrayNotEmpty({
    message: 'Marca al menos un cilindro que cubra este comprobante',
  })
  @IsInt({ each: true })
  balonesCubiertos?: number[];

  @ApiPropertyOptional({
    type: [Number],
    description:
      'Recarga externa: ids de los cilindros que llegaron, estén o no en el comprobante. Solo aplica con guardarBalonesAlmacen; sin enviar = todos los que siguen en planta.',
  })
  @IsOptional()
  @IsArray()
  @IsInt({ each: true })
  balonesLlegados?: number[];

  @ApiPropertyOptional({
    type: [GasCilindroDto],
    description:
      'Gas con que llegó cada cilindro sin comprobante. Entra al stock una sola vez: la compra que lo cubra después solo se asocia.',
  })
  @IsOptional()
  @IsArray()
  @ValidateNested({ each: true })
  @Type(() => GasCilindroDto)
  gasLlegados?: GasCilindroDto[];
}

export class AsignarCilindrosCompraDto extends AuditoriaDto {
  @ApiProperty({
    type: [Number],
    description:
      'Ids de los cilindros de la guía de recarga que cubre la compra (reemplaza la lista actual)',
  })
  @IsArray()
  @ArrayNotEmpty({
    message: 'Marca al menos un cilindro que cubra este comprobante',
  })
  @IsInt({ each: true })
  balones!: number[];
}

export class ActualizarCompraCabeceraDto extends AuditoriaDto {
  @ApiPropertyOptional({ maxLength: 500 })
  @IsOptional()
  @IsString()
  @MaxLength(500)
  glosa?: string;

  @ApiPropertyOptional({ example: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idCondicionPago?: number;

  @ApiPropertyOptional({ example: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idCategoriaGasto?: number;

  @ApiPropertyOptional({ example: true })
  @IsOptional()
  @IsBoolean()
  declararSunat?: boolean;

  @ApiPropertyOptional({ example: '2026-10-12' })
  @IsOptional()
  @IsDateString()
  fechaVencimiento?: string;

  @ApiPropertyOptional({ type: [CompraCuotaDto] })
  @IsOptional()
  @IsArray()
  @ValidateNested({ each: true })
  @Type(() => CompraCuotaDto)
  cuotas?: CompraCuotaDto[];

  @ApiPropertyOptional({
    example: 1,
    description: 'Medio de pago (compra al contado)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idMedioPago?: number;

  @ApiPropertyOptional({
    description:
      'Cuenta bancaria de la empresa de la que sale el dinero. Obligatoria cuando el medio de pago la exige.',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idCuentaBancaria?: number;

  @ApiPropertyOptional({ maxLength: 80 })
  @IsOptional()
  @IsString()
  @MaxLength(80)
  numeroOperacion?: string;

  @ApiPropertyOptional({
    example: 18,
    minimum: 0,
    maximum: 100,
    description:
      'Nuevo porcentaje de IGV (0 a 100, 2 decimales). Recalcula base imponible e IGV; si no se envía se conserva.',
  })
  @IsOptional()
  @Type(() => Number)
  @IsNumber({ maxDecimalPlaces: 2 })
  @Min(0)
  @Max(100)
  porcentajeIgv?: number;

  @ApiPropertyOptional({
    example: '2026-11-11',
    description:
      'Nueva fecha de gasto. Mueve el pago a la caja de esa fecha (debe estar abierta); si la caja original está cerrada se recalcula su arqueo.',
  })
  @IsOptional()
  @IsDateString()
  fecha?: string;

  @ApiPropertyOptional({
    example: '2026-11-10',
    description:
      'Fecha de emisión del comprobante; null vacía la fecha (vuelve a pendiente de comprobante)',
  })
  @IsOptional()
  @IsDateString()
  fechaEmision?: string | null;

  @ApiPropertyOptional({
    example: 1,
    description: 'null vacía el tipo de comprobante',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idTipoComprobante?: number | null;

  @ApiPropertyOptional({
    example: 'F001',
    maxLength: 10,
    description: "'' vacía la serie",
  })
  @IsOptional()
  @IsString()
  @MaxLength(10)
  serie?: string;

  @ApiPropertyOptional({
    example: '00001234',
    maxLength: 15,
    description: "'' vacía el número",
  })
  @IsOptional()
  @IsString()
  @MaxLength(15)
  numero?: string;
}

export class ActualizarCompraDetalleDto extends AuditoriaDto {
  @ApiPropertyOptional({
    example: 12,
    description:
      'Nueva cantidad (si baja y afecta stock, genera SALIDA diferencial)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsNumber()
  cantidad?: number;

  @ApiPropertyOptional({
    example: 45.5,
    description:
      'Precio unitario con IGV. Admite hasta 6 decimales: el frontend puede enviarlo derivado del importe total de la línea (importe / cantidad).',
  })
  @IsOptional()
  @Type(() => Number)
  @IsNumber(PRECIO_UNITARIO_NUMBER_OPTIONS)
  @Min(0)
  precioUnitario?: number;
}

export class CreateCompraDetalleLineaDto extends AuditoriaDto {
  @ApiProperty({ example: 1, description: 'ID del producto' })
  @Type(() => Number)
  @IsInt()
  @IsNotEmpty()
  idProducto!: number;

  @ApiProperty({ example: 10 })
  @Type(() => Number)
  @IsNumber()
  cantidad!: number;

  @ApiPropertyOptional({
    example: 45.5,
    description:
      'Precio unitario con IGV. Admite hasta 6 decimales: el frontend puede enviarlo derivado del importe total de la línea (importe / cantidad).',
  })
  @IsOptional()
  @Type(() => Number)
  @IsNumber(PRECIO_UNITARIO_NUMBER_OPTIONS)
  @Min(0)
  precioUnitario?: number;

  @ApiPropertyOptional({
    example: 1,
    description: 'ID de clasificación de gasto',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idClasificacionGasto?: number;

  @ApiPropertyOptional({
    example: 'Recarga de gas oxígeno 10m3',
    maxLength: 300,
  })
  @IsOptional()
  @IsString()
  @MaxLength(300)
  descripcion?: string;

  @ApiPropertyOptional({ example: 1 })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idUnidadMedida?: number;

  @ApiPropertyOptional({
    example: 1,
    description: 'Almacén de la línea (por defecto el de la cabecera)',
  })
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  idAlmacen?: number;
}

export class CompraBalonDto {
  @ApiProperty({
    example: 'BAL-OXM10-020',
    description: 'Código con el que entra al libro',
  })
  @IsString()
  @MaxLength(50)
  codigoBalon!: string;

  @ApiPropertyOptional({ example: 'J25642171' })
  @IsOptional()
  @IsString()
  @MaxLength(60)
  numeroSerie?: string;

  @ApiProperty()
  @Type(() => Number)
  @IsNumber()
  idTipoBalon!: number;

  @ApiPropertyOptional()
  @Type(() => Number)
  @IsOptional()
  @IsNumber()
  idProductoGas?: number;

  @ApiPropertyOptional()
  @Type(() => Number)
  @IsOptional()
  @IsNumber()
  idMarcaCilindro?: number;

  @ApiPropertyOptional()
  @IsOptional()
  @IsDateString()
  fechaFabricacion?: string;

  @ApiPropertyOptional({
    description: 'Última prueba hidrostática del cilindro comprado',
  })
  @IsOptional()
  @IsDateString()
  fechaUltimaPruebaHidrostatica?: string;

  @ApiPropertyOptional({
    example: 10,
    description:
      'Gas que trae el cilindro. Si es mayor a cero, entra al stock del producto como INGRESO',
  })
  @Type(() => Number)
  @IsOptional()
  @IsNumber()
  @Min(0)
  cantidadGas?: number;
}

export class RegistrarBalonesCompraDto extends AuditoriaDto {
  @ApiProperty({ type: () => [CompraBalonDto] })
  @IsArray()
  @ArrayNotEmpty()
  @ValidateNested({ each: true })
  @Type(() => CompraBalonDto)
  balones!: CompraBalonDto[];
}

/** Vincula a la compra un archivo ya subido a storage (carpeta compras/). */
export class AgregarAdjuntoCompraDto extends AuditoriaDto {
  @ApiProperty({
    description: 'ID en gen_archivo devuelto por POST /storage/upload',
  })
  @Type(() => Number)
  @IsInt()
  @Min(1)
  idArchivo: number;

  @ApiPropertyOptional({ example: 'Factura del proveedor' })
  @IsOptional()
  @IsString()
  @MaxLength(150)
  descripcion?: string;
}
