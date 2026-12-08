import express from 'express';
import cors from 'cors';
import transactionRoutes from './routes/transactionRoutes';
import deliveryRoutes from './routes/deliveryRoutes';
import healthRoutes from './routes/healthRoutes';
import monitoringRoutes from './routes/monitoringRoutes';
import { hostname } from 'node:os';

const app = express();

app.use(cors());
app.use(express.json());
app.use((_req, res, next) => {
  res.setHeader('X-Instance-ID', hostname());
  next();
});
app.use(transactionRoutes);
app.use(deliveryRoutes);
app.use(healthRoutes);
app.use(monitoringRoutes);

export default app;
