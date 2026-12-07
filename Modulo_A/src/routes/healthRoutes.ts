import { Router, Request, Response } from 'express';
import { hostname } from 'node:os';
import { MODULO_B_URL, MODULO_C_URL } from '../config';

const router = Router();

router.get('/health', (_req: Request, res: Response) => {
  return res.status(200).json({
    estado: 'ok',
    instance_id: hostname()
  });
});

router.get('/api/salud', async (_req: Request, res: Response) => {
  const [postgres, mongo] = await Promise.all([
    fetch(`${MODULO_B_URL.replace(/\/transacciones\/?$/, '')}/bd/listo`),
    fetch(`${MODULO_C_URL.replace(/\/api\/auditoria\/?$/, '')}/health`)
  ].map(async (promesa) => {
    try {
      const respuesta = await promesa;
      return { disponible: respuesta.ok, http: respuesta.status };
    } catch {
      return { disponible: false, http: null };
    }
  }));

  const disponible = postgres.disponible && mongo.disponible;
  return res.status(disponible ? 200 : 503).json({
    estado: disponible ? 'ok' : 'degradado',
    bases_de_datos: {
      postgres,
      mongo
    }
  });
});

export default router;
