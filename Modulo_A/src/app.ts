import express from 'express';
import cors from 'cors';
import transactionRoutes from './routes/transactionRoutes';
import deliveryRoutes from './routes/deliveryRoutes';
import healthRoutes from './routes/healthRoutes';

const app = express();

app.use(cors());
app.use(express.json());
app.use(transactionRoutes);
app.use(deliveryRoutes);
app.use(healthRoutes);

export default app;
