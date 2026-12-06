// Contratos de interfaces según el documento del proyecto
export interface TransaccionRequest {
  monto: number;
  moneda: string;
  cuenta_origen: string;
  cuenta_destino: string;
  descripcion?: string;
}

export interface TransaccionRespuestaB {
  transaccion_id: string;
  estado: string;
  marca_de_tiempo: string;
}

export interface AuditoriaRespuestaC {
  auditoria_id: string;
  estado: string;
  timestamp: string;
}

export interface PedidoRequest {
  cliente: string;
  direccion: string;
  descripcion: string;
}

export interface AsignacionRequest {
  pedido_id: string;
  repartidor: string;
}

export interface EstadoEntregaRequest {
  estado: string;
}