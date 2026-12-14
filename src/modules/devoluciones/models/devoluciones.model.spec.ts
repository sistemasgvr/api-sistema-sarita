import { plainToInstance } from 'class-transformer';
import { validate } from 'class-validator';
import { DatabaseService } from '../../../database/database.service';
import {
  AnularDevolucionDto,
  CreateDevolucionDto,
  FiltroDevolucionesDto,
} from '../dto/devoluciones.dto';
import { DevolucionesModel } from './devoluciones.model';

describe('DevolucionesModel', () => {
  function setup() {
    const db = {
      callFunctionJson: jest.fn().mockResolvedValue({ registro: { id: 1 } }),
    };
    return {
      db,
      model: new DevolucionesModel(db as unknown as DatabaseService),
    };
  }

  it('crear envía p_datos con claves camelCase y el usuario a ven_crear_devolucion', async () => {
    const { db, model } = setup();
    const dto = plainToInstance(CreateDevolucionDto, {
      idComprobante: 10,
      fecha: '2026-12-11',
      idAlmacen: 2,
      monto: 150,
      idMedioPago: 5,
      lineas: [
        {
          idComprobanteDetalle: 7,
          cantidad: 1,
          devolverBalon: true,
          montoGarantia: 40,
        },
        { idComprobanteDetalle: 8, cantidad: 2 },
      ],
      idUsuarioAuditoria: 3,
    });

    await model.crear(dto);

    const [fn, args] = db.callFunctionJson.mock.calls[0] as [
      string,
      [string, number],
    ];
    expect(fn).toBe('ven_crear_devolucion');
    expect(args).toHaveLength(2);
    const datos = JSON.parse(args[0]) as Record<string, unknown>;
    expect(datos).toMatchObject({
      idComprobante: 10,
      fecha: '2026-12-11',
      idAlmacen: 2,
      monto: 150,
      idMedioPago: 5,
      lineas: [
        {
          idComprobanteDetalle: 7,
          cantidad: 1,
          devolverBalon: true,
          montoGarantia: 40,
        },
        {
          idComprobanteDetalle: 8,
          cantidad: 2,
          devolverBalon: false,
          montoGarantia: 0,
        },
      ],
    });
    expect(datos).not.toHaveProperty('idUsuarioAuditoria');
    expect(args[1]).toBe(3);
  });

  it('anular envía id, motivo y usuario a ven_anular_devolucion', async () => {
    const { db, model } = setup();
    await model.anular(4, {
      motivo: 'Error de registro',
      idUsuarioAuditoria: 9,
    });
    expect(db.callFunctionJson).toHaveBeenCalledWith('ven_anular_devolucion', [
      4,
      'Error de registro',
      9,
    ]);
  });

  it('listar envía null en filtros ausentes y calcula el offset', async () => {
    const { db, model } = setup();
    const filtros = plainToInstance(FiltroDevolucionesDto, {
      pagina: 3,
      limite: 20,
    });
    await model.listar(filtros);
    expect(db.callFunctionJson).toHaveBeenCalledWith(
      'ven_listar_devoluciones',
      [null, 20, 40, null, null, null, false],
    );
  });

  it('obtenerComprobante llama ven_obtener_comprobante_para_devolucion', async () => {
    const { db, model } = setup();
    await model.obtenerComprobante(15);
    expect(db.callFunctionJson).toHaveBeenCalledWith(
      'ven_obtener_comprobante_para_devolucion',
      [15],
    );
  });

  it('valida que la anulación tenga motivo', async () => {
    const errores = await validate(
      plainToInstance(AnularDevolucionDto, { motivo: '' }),
    );
    expect(errores.map((e) => e.property)).toContain('motivo');
  });

  it('valida que cada línea tenga cantidad no negativa', async () => {
    const dto = plainToInstance(CreateDevolucionDto, {
      idComprobante: 1,
      lineas: [{ idComprobanteDetalle: 1, cantidad: -1 }],
    });
    const errores = await validate(dto);
    expect(JSON.stringify(errores)).toContain('cantidad');
  });
});
