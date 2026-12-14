import { Module } from '@nestjs/common';
import { DevolucionesController } from './controllers/devoluciones.controller';
import { DevolucionesLogic } from './logic/devoluciones.logic';
import { DevolucionesModel } from './models/devoluciones.model';

@Module({
  controllers: [DevolucionesController],
  providers: [DevolucionesLogic, DevolucionesModel],
  exports: [DevolucionesLogic],
})
export class DevolucionesModule {}
