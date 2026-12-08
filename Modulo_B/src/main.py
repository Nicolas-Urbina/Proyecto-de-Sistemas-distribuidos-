import logging
import socket

from fastapi import FastAPI
from sqlalchemy import create_engine, text

from .config import engine
from .exception_handlers import registrar_manejadores_excepciones
from .routes.requests import router as pedidos_router
from .routes.transactions import router as transacciones_router
from .routes.delivery import router as entregas_router
from .routes.health import router as salud_router

logger = logging.getLogger(__name__)
app = FastAPI()

@app.middleware("http")
async def identificar_instancia(request, call_next):
    response = await call_next(request)
    response.headers["X-Instance-ID"] = socket.gethostname()
    return response

registrar_manejadores_excepciones(app)
app.include_router(pedidos_router)
app.include_router(transacciones_router)
app.include_router(entregas_router)
app.include_router(salud_router)

@app.get("/")
def raiz():
    return {"servicio": "pedidos", "estado": "activo"}
