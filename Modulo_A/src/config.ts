export const PORT = process.env.PORT ? parseInt(process.env.PORT) : 8080;

export const MODULO_B_URL = process.env.MODULO_B_URL || 'http://modulo-b:5000/transacciones';
export const MODULO_B_PEDIDOS_URL = process.env.MODULO_B_PEDIDOS_URL || 'http://modulo-b:5000/pedidos';
export const MODULO_B_ASIGNAR_URL = process.env.MODULO_B_ASIGNAR_URL || 'http://modulo-b:5000/entregas/asignar';
export const MODULO_B_ESTADO_URL = process.env.MODULO_B_ESTADO_URL || 'http://modulo-b:5000/entregas';
export const MODULO_B_SEGUIMIENTO_URL = process.env.MODULO_B_SEGUIMIENTO_URL || 'http://modulo-b:5000/pedidos';
export const MODULO_B_CANCELAR_URL = process.env.MODULO_B_CANCELAR_URL || 'http://modulo-b:5000/transacciones';
export const MODULO_C_URL = process.env.MODULO_C_URL || 'http://modulo-c:6001/auditoria';
export const MODULO_MONITOR_URL = process.env.MODULO_MONITOR_URL || 'http://cluster-monitor:9000/snapshot';
