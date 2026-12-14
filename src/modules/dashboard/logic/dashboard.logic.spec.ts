import { DashboardModel } from '../models/dashboard.model';
import { DashboardLogic } from './dashboard.logic';

describe('DashboardLogic.kpiVentas con devoluciones', () => {
  function setup() {
    const model = {
      ventasNetas: jest.fn().mockResolvedValue(920),
      devoluciones: jest.fn().mockResolvedValue({ total: 80, cantidad: 2 }),
    };
    return {
      model,
      logic: new DashboardLogic(model as unknown as DashboardModel),
    };
  }

  it('devuelve ventas netas (ya restadas) junto al total y cantidad de devoluciones del mismo rango', async () => {
    const { model, logic } = setup();
    const params = {
      fechaDesde: '2026-12-01',
      fechaHasta: '2026-12-31',
      idCliente: 4,
    };

    const result = await logic.kpiVentas(params);

    expect(result).toEqual({
      totalVentasNetas: 920,
      totalDevoluciones: 80,
      cantidadDevoluciones: 2,
    });
    expect(model.devoluciones).toHaveBeenCalledWith(params);
  });

  it('sin devoluciones informa 0', async () => {
    const { model, logic } = setup();
    model.devoluciones.mockResolvedValue(null);
    const result = await logic.kpiVentas({});
    expect(result.totalDevoluciones).toBe(0);
    expect(result.cantidadDevoluciones).toBe(0);
  });
});
