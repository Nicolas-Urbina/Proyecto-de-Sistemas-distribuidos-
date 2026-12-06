import { MODULO_B_CANCELAR_URL } from '../config';


export async function compensarTransaccion(transaccionId: string): Promise<boolean> {
  try {
    const respuesta = await fetch(`${MODULO_B_CANCELAR_URL}/${encodeURIComponent(transaccionId)}`, {
      method: 'DELETE'
    });
    return respuesta.ok;
  } catch (error: unknown) {
    const mensaje = error instanceof Error ? error.message : 'Error desconocido';
    console.error('No se pudo compensar la operación en Módulo B:', mensaje);
    return false;
  }
}
