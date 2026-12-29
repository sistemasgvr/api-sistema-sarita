import { plainToInstance } from 'class-transformer';
import { validate } from 'class-validator';
import { DatabaseService } from '../../../database/database.service';
import {
  FiltroDocSalidaDto,
  FinalizarRecargaDto,
} from '../dto/documentos-salida.dto';
import { DocumentosSalidaModel } from './documentos-salida.model';

describe('Documentos de salida: recarga externa por partes', () => {
  function setup() {
    const db = { callFunctionJson: jest.fn().mockResolvedValue({}) };
    return {
      db,
      model: new DocumentosSalidaModel(db as unknown as DatabaseService),
    };
  }
  const base = { fechaLlegadaAlmacen: '2026-12-28', idAlmacen: 2 };

  it('envía cilindros y guía del proveedor al final de bal_finalizar_recarga_planta', async () => {
    const { db, model } = setup();
    await model.finalizarRecarga(4, {
      ...base,
      balones: [8, 9],
      serieGuiaIngreso: 'T002',
      numeroGuiaIngreso: '15',
      gasLlegados: [{ idBalon: 8, cantidad: 9.5 }],
    } as FinalizarRecargaDto);
    const [fn, args] = db.callFunctionJson.mock.calls[0];
    expect(fn).toBe('bal_finalizar_recarga_planta');
    expect(args).toHaveLength(15);
    expect(args.slice(11, 14)).toEqual([[8, 9], 'T002', '15']);
    expect(JSON.parse(args[14])).toEqual([{ id_balon: 8, cantidad: 9.5 }]);
  });

  it('sin lista envía NULL (ingresan todos los pendientes)', async () => {
    const { db, model } = setup();
    await model.finalizarRecarga(4, base as FinalizarRecargaDto);
    expect(db.callFunctionJson.mock.calls[0][1].slice(11)).toEqual([
      null,
      null,
      null,
      null,
    ]);
  });

  it('pasa el avance de recarga como último filtro del listado', async () => {
    const { db, model } = setup();
    await model.listar({
      avanceRecarga: 'FALTA_COMPROBANTE',
    } as FiltroDocSalidaDto);
    const [, args] = db.callFunctionJson.mock.calls[0];
    expect(args).toHaveLength(16);
    expect(args[15]).toBe('FALTA_COMPROBANTE');
  });

  it('rechaza un avance desconocido y una lista de cilindros vacía', async () => {
    const filtro = plainToInstance(FiltroDocSalidaDto, { avanceRecarga: 'X' });
    expect((await validate(filtro)).map((e) => e.property)).toEqual([
      'avanceRecarga',
    ]);
    const dto = plainToInstance(FinalizarRecargaDto, { ...base, balones: [] });
    expect((await validate(dto)).map((e) => e.property)).toEqual(['balones']);
  });

  it.each([
    [[{ idBalon: 8, cantidad: 9.5 }], 0],
    [[{ idBalon: 8, cantidad: 0 }], 1],
    [[{ cantidad: 5 }], 1],
  ])('valida el gas anotado por cilindro %j', async (gasLlegados, errores) => {
    const dto = plainToInstance(FinalizarRecargaDto, { ...base, gasLlegados });
    expect(await validate(dto)).toHaveLength(errores);
  });
});
