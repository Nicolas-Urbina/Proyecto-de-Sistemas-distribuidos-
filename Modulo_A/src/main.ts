import app from './app';
import { PORT } from './config';

app.listen(PORT, '0.0.0.0', () => {
  console.log(`Módulo A (Gateway) escuchando en http://0.0.0.0:${PORT}`);
});
