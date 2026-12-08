import { Router, Request, Response } from 'express';
import crypto from 'crypto';
import { AuditoriaRespuestaC, PedidoRequest, TransaccionRequest, TransaccionRespuestaB } from '../interfaces';
import { MODULO_B_URL, MODULO_B_PEDIDOS_URL, MODULO_B_CANCELAR_URL, MODULO_C_URL } from '../config';
import { compensarTransaccion } from '../services/transactions';

const router = Router();

router.post('/api/transacciones', async (req: Request, res: Response) => {
  const body: unknown = req.body;
  if (typeof body !== 'object' || body === null || Array.isArray(body)) {
    return res.status(400).json({
      error: 'Payload inválido',
      mensaje: 'El cuerpo de la solicitud debe ser un objeto JSON.'
    });
  }

  const payload = body as Partial<TransaccionRequest>;
  const { monto, moneda, cuenta_origen, cuenta_destino, descripcion } = payload;

  // 1. Validación del payload de entrada
  if (!monto || !moneda || !cuenta_origen || !cuenta_destino) {
    return res.status(400).json({
      error: 'Payload inválido',
      mensaje: 'Faltan campos obligatorios: monto, moneda, cuenta_origen o cuenta_destino.'
    });
  }

  let transaccionId: string | undefined;
  try {
    // 2. Paso 1 del flujo: Petición HTTP al Módulo B (Dominio / PostgreSQL)
    const resModuloB = await fetch(MODULO_B_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        monto,
        moneda,
        cuenta_origen,
        cuenta_destino,
        descripcion: descripcion || ''
      })
    });

    if (!resModuloB.ok) {
      const errB = await resModuloB.text();
      return res.status(502).json({
        error: 'Fallo al procesar con Módulo B',
        status: resModuloB.status,
        detalle: errB
      });
    }

    const dataB: TransaccionRespuestaB = await resModuloB.json();
    const instanciaB = resModuloB.headers.get('x-instance-id');
    transaccionId = dataB.transaccion_id;

    // 3. Paso 2 del flujo: Generar hash SHA-256 y notificar al Módulo C (Auditoría / MongoDB)
    const payloadHash = crypto
      .createHash('sha256')
      .update(JSON.stringify(payload))
      .digest('hex');

    const origenIp = req.ip || req.socket.remoteAddress || '127.0.0.1';

    const resModuloC = await fetch(MODULO_C_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        monto,
        moneda,
        cuenta_origen,
        cuenta_destino,
        descripcion: descripcion || '',
        transaccion_id: dataB.transaccion_id,
        evento: 'TRANSACCION_REGISTRADA',
        origen_ip: origenIp,
        payload_hash: payloadHash
      })
    });

    if (!resModuloC.ok) {
      const errC = await resModuloC.text();
      const compensada = await compensarTransaccion(dataB.transaccion_id);
      return res.status(502).json({
        error: 'Fallo al auditar con Módulo C',
        status: resModuloC.status,
        detalle: errC,
        compensacion: compensada ? 'La operación fue revertida en PostgreSQL.' : 'No se pudo revertir PostgreSQL.'
      });
    }

    const dataC: AuditoriaRespuestaC = await resModuloC.json();
    res.setHeader('X-Modulo-B-Instance', instanciaB || 'no disponible');
    res.setHeader('X-Modulo-C-Instance', resModuloC.headers.get('x-instance-id') || 'no disponible');

    // 4. Retorno exitoso al cliente exterior (Postman/curl)[cite: 1, 4]
    return res.status(201).json({
      mensaje: 'Operación completada exitosamente en el sistema distribuido',
      transaccion: dataB,
      auditoria: dataC
    });

  } catch (error: unknown) {
    if (transaccionId) {
      await compensarTransaccion(transaccionId);
    }
    const mensaje = error instanceof Error ? error.message : 'Error desconocido';
    console.error('Error de red interna en Módulo A:', mensaje);
    return res.status(503).json({
      error: 'Error de comunicación en red distribuida',
      mensaje
    });
  }
});

// Crea un pedido 
router.post('/api/pedidos', async (req: Request, res: Response) => {
  const body: unknown = req.body;
  if (typeof body !== 'object' || body === null || Array.isArray(body)) {
    return res.status(400).json({
      error: 'Payload inválido',
      mensaje: 'El cuerpo de la solicitud debe ser un objeto JSON.'
    });
  }

  const payload = body as Partial<PedidoRequest>;
  const { cliente, direccion, descripcion } = payload;
  if (
    typeof cliente !== 'string' ||
    !cliente.trim() ||
    typeof direccion !== 'string' ||
    !direccion.trim() ||
    typeof descripcion !== 'string' ||
    !descripcion.trim()
  ) {
    return res.status(400).json({
      error: 'Payload inválido',
      mensaje: 'Los campos cliente, direccion y descripcion son obligatorios.'
    });
  }

  const pedido = {
    cliente: cliente.trim(),
    direccion: direccion.trim(),
    descripcion: descripcion.trim()
  };

  let pedidoIdCreado: string | undefined;
  try {
    const resModuloB = await fetch(MODULO_B_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        monto: 0,
        moneda: 'N/A',
        cuenta_origen: pedido.cliente,
        cuenta_destino: pedido.direccion,
        descripcion: pedido.descripcion
      })
    });

    if (!resModuloB.ok) {
      const errB = await resModuloB.text();
      return res.status(502).json({
        error: 'Fallo al registrar el pedido en Módulo B',
        status: resModuloB.status,
        detalle: errB
      });
    }

    const dataB: TransaccionRespuestaB = await resModuloB.json();
    const instanciaB = resModuloB.headers.get('x-instance-id');
    pedidoIdCreado = dataB.transaccion_id;
    const payloadHash = crypto
      .createHash('sha256')
      .update(JSON.stringify(pedido))
      .digest('hex');
    const origenIp = req.ip || req.socket.remoteAddress || '127.0.0.1';

    const resModuloC = await fetch(MODULO_C_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        cuenta_origen: pedido.cliente,
        cuenta_destino: pedido.direccion,
        descripcion: pedido.descripcion,
        transaccion_id: dataB.transaccion_id,
        evento: 'PEDIDO_CREADO',
        origen_ip: origenIp,
        payload_hash: payloadHash
      })
    });

    if (!resModuloC.ok) {
      const errC = await resModuloC.text();
      const compensada = await compensarTransaccion(dataB.transaccion_id);
      return res.status(502).json({
        error: 'Fallo al auditar el pedido en Módulo C',
        status: resModuloC.status,
        detalle: errC,
        compensacion: compensada ? 'El pedido fue revertido en PostgreSQL.' : 'No se pudo revertir PostgreSQL.'
      });
    }

    const dataC: AuditoriaRespuestaC = await resModuloC.json();
    res.setHeader('X-Modulo-B-Instance', instanciaB || 'no disponible');
    res.setHeader('X-Modulo-C-Instance', resModuloC.headers.get('x-instance-id') || 'no disponible');
    return res.status(201).json({
      mensaje: 'Pedido creado exitosamente',
      pedido: {
        pedido_id: dataB.transaccion_id,
        cliente: pedido.cliente,
        direccion: pedido.direccion,
        descripcion: pedido.descripcion,
        estado: dataB.estado,
        fecha: dataB.marca_de_tiempo
      },
      auditoria: dataC
    });
  } catch (error: unknown) {
    if (pedidoIdCreado) {
      await compensarTransaccion(pedidoIdCreado);
    }
    const mensaje = error instanceof Error ? error.message : 'Error desconocido';
    console.error('Error de red interna al crear pedido:', mensaje);
    return res.status(503).json({
      error: 'Error de comunicación en red distribuida',
      mensaje
    });
  }
});

// Consulta pedidos: el gateway no persiste ni transforma la respuesta de B.
router.get('/api/pedidos', async (_req: Request, res: Response) => {
  try {
    const resModuloB = await fetch(MODULO_B_PEDIDOS_URL);
    const contenido = await resModuloB.text();

    if (!resModuloB.ok) {
      return res.status(502).json({
        error: 'Fallo al consultar pedidos en Módulo B',
        status: resModuloB.status,
        detalle: contenido
      });
    }

    try {
      res.setHeader('X-Modulo-B-Instance', resModuloB.headers.get('x-instance-id') || 'no disponible');
      return res.status(resModuloB.status).json(JSON.parse(contenido));
    } catch {
      return res.status(502).json({
        error: 'Respuesta inválida de Módulo B',
        mensaje: 'El servicio de pedidos no devolvió JSON válido.'
      });
    }
  } catch (error: unknown) {
    const mensaje = error instanceof Error ? error.message : 'Error desconocido';
    console.error('Error de red al consultar pedidos:', mensaje);
    return res.status(503).json({
      error: 'Error de comunicación en red distribuida',
      mensaje
    });
  }
});

// Consulta las auditorías persistidas en MongoDB a través del gateway.
router.get('/api/auditoria', async (_req: Request, res: Response) => {
  try {
    const resModuloC = await fetch(MODULO_C_URL);
    const contenido = await resModuloC.text();

    if (!resModuloC.ok) {
      return res.status(resModuloC.status === 503 ? 503 : 502).json({
        error: 'Fallo al consultar auditorías en Módulo C',
        status: resModuloC.status,
        detalle: contenido
      });
    }

    try {
      res.setHeader('X-Modulo-C-Instance', resModuloC.headers.get('x-instance-id') || 'no disponible');
      return res.status(200).json(JSON.parse(contenido));
    } catch {
      return res.status(502).json({
        error: 'Respuesta inválida de Módulo C',
        mensaje: 'El servicio de auditoría no devolvió JSON válido.'
      });
    }
  } catch (error: unknown) {
    const mensaje = error instanceof Error ? error.message : 'Error desconocido';
    console.error('Error de red al consultar auditorías:', mensaje);
    return res.status(503).json({
      error: 'Error de comunicación en red distribuida',
      mensaje
    });
  }
});

// Elimina una transacción/pedido y sus auditorías asociadas.
router.delete('/api/transacciones/:transaccion_id', async (req: Request, res: Response) => {
  const transaccionId = req.params.transaccion_id;
  if (typeof transaccionId !== 'string' || !transaccionId.trim()) {
    return res.status(400).json({
      error: 'Payload inválido',
      mensaje: 'El transaccion_id es obligatorio.'
    });
  }

  try {
    const resModuloB = await fetch(
      `${MODULO_B_CANCELAR_URL}/${encodeURIComponent(transaccionId.trim())}`,
      { method: 'DELETE' }
    );
    const contenidoB = await resModuloB.text();
    if (!resModuloB.ok) {
      return res.status(resModuloB.status === 404 ? 404 : 502).json({
        error: 'No se pudo eliminar la transacción en Módulo B',
        status: resModuloB.status,
        detalle: contenidoB
      });
    }

    const resModuloC = await fetch(
      `${MODULO_C_URL}?transaccion_id=${encodeURIComponent(transaccionId.trim())}`,
      { method: 'DELETE' }
    );
    const contenidoC = await resModuloC.text();
    if (!resModuloC.ok) {
      return res.status(503).json({
        error: 'La transacción fue eliminada, pero no se pudo eliminar su auditoría',
        status: resModuloC.status,
        detalle: contenidoC
      });
    }
    res.setHeader('X-Modulo-B-Instance', resModuloB.headers.get('x-instance-id') || 'no disponible');
    res.setHeader('X-Modulo-C-Instance', resModuloC.headers.get('x-instance-id') || 'no disponible');

    let auditoria: unknown;
    try {
      auditoria = JSON.parse(contenidoC);
    } catch {
      auditoria = { detalle: contenidoC };
    }
    return res.status(200).json({
      mensaje: 'Transacción y auditorías eliminadas',
      transaccion_id: transaccionId.trim(),
      auditoria
    });
  } catch (error: unknown) {
    const mensaje = error instanceof Error ? error.message : 'Error desconocido';
    console.error('Error de red al eliminar la transacción:', mensaje);
    return res.status(503).json({
      error: 'Error de comunicación en red distribuida',
      mensaje
    });
  }
});

export default router;
