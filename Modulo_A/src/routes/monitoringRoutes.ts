import { Router, Request, Response } from 'express';
import { MODULO_MONITOR_URL } from '../config';

const router = Router();

router.get('/api/monitoring', async (_req: Request, res: Response) => {
  try {
    const response = await fetch(MODULO_MONITOR_URL, {
      signal: AbortSignal.timeout(5000)
    });
    const body = await response.text();
    res.status(response.status);
    res.type('application/json').send(body);
  } catch (error: unknown) {
    const message = error instanceof Error ? error.message : 'Error desconocido';
    console.error('Error al consultar el monitor del clúster:', message);
    res.status(503).json({
      error: 'Monitor del clúster no disponible',
      mensaje: message
    });
  }
});

export default router;
