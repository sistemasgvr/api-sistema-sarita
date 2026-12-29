import { ApiProperty } from '@nestjs/swagger';
import { IsInt, IsNumber, IsPositive } from 'class-validator';

/** Gas con que llegó un cilindro de recarga externa que aún no tiene comprobante. */
export class GasCilindroDto {
  @ApiProperty()
  @IsInt()
  idBalon!: number;

  @ApiProperty({
    description: 'Cantidad en la unidad de la capacidad del cilindro',
  })
  @IsNumber({ maxDecimalPlaces: 4 })
  @IsPositive({ message: 'Indica cuánto gas trae el cilindro' })
  cantidad!: number;
}

/** Formato que reciben com_crear_compra y bal_finalizar_recarga_planta (p_gas_llegados). */
export function gasLlegadosAJson(gas?: GasCilindroDto[]): string | null {
  if (!gas?.length) return null;
  return JSON.stringify(
    gas.map((g) => ({ id_balon: g.idBalon, cantidad: g.cantidad })),
  );
}
